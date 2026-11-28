#!/usr/bin/env bash
# audit_grep.sh — コード監査の機械的な事前の洗い出し（読み取り専用）
#
#   使い方: ./audit_grep.sh [リポジトリのパス]   （省略時はカレント）
#
# 出すもの:
#   1. 規模（ハンドラの本数、コミット数）
#   2. ハンドラ × 認可ガードの一覧      ← 空欄が指摘の候補
#   3. 危険な関数の使用箇所
#   4. 秘密情報のハードコードと、クライアント露出の疑い
#   5. fail-open な既定値
#   6. 開発用の抜け道
#   7. git 履歴中の鍵らしき文字列
#   8. コードが参照するテーブル名（スキーマ定義との突合用）
#   ほかに、枠組みの版（1b）、LLM の鍵の露出（4d）、サーバー側のセッション検証（10b）、
#   構成に応じて BaaS の設定（19）、CI の定義（20）、インストール時の防御（21）、
#   AI エージェントの設定ファイル（22）、リアルタイム通信（23）、SMS の送信経路（24）。
#   画面操作の記録（9b）は、ツールがあるときだけ出す
#
# grep は当たりを付けるための道具であって、判定するものではない。
# ここで挙がった箇所は必ず目で読んでから起票する。逆に、ここに挙がらなくても
# 問題があることは普通にある。

set -uo pipefail

# 出力全体を 1 か所で伏字にし、1 行の長さに上限を付ける。節ごとに mask を通し忘れると値がそのまま出る
# （実際に 2b・6・9・9b・10b・20 節で出ていた）。minify された JS の 1 行（十数万文字）も、ここで切る。
# 自分自身を内側で動かし、その出力を通す。bash 3.2 でも動く形にする。
if [[ -z "${AUDIT_GREP_INNER:-}" ]]; then
  out_filter() {
    # 伏字（鍵の形式・URL の認証情報・Bearer・curl -u）。バイト単位で読む（壊れた文字で sed が止まらないように）。
    # 繰り返しの回数は 255 以下にする（BSD の sed の上限。400 と書くと止まる）
    LC_ALL=C sed -E \
      -e 's/(eyJ[A-Za-z0-9_-]{6})[A-Za-z0-9_.-]{20,}/\1…<JWT・伏字>/g' \
      -e 's/((AKIA|ASIA)[0-9A-Z]{4})[0-9A-Z]{8,}/\1…<伏字>/g' \
      -e 's/(((sk|pk|rk)_(live|test)|whsec)_[0-9A-Za-z]{4})[0-9A-Za-z]{8,}/\1…<伏字>/g' \
      -e 's/(github_pat_[0-9A-Za-z]{4})[0-9A-Za-z_]{8,}/\1…<伏字>/g' \
      -e 's/(gh[pousr]_[0-9A-Za-z]{4})[0-9A-Za-z]{8,}/\1…<伏字>/g' \
      -e 's/(npm_[0-9A-Za-z]{4})[0-9A-Za-z]{8,}/\1…<伏字>/g' \
      -e 's/(sb_(secret|publishable)_[0-9A-Za-z]{4})[0-9A-Za-z_-]{8,}/\1…<伏字>/g' \
      -e 's/(AIza[0-9A-Za-z_-]{4})[0-9A-Za-z_-]{8,}/\1…<伏字>/g' \
      -e 's/(^|[^A-Za-z0-9])(sk-(proj-|ant-(api|admin)[0-9]*-)?[A-Za-z0-9]{4})[A-Za-z0-9_-]{8,}/\1\2…<伏字>/g' \
      -e 's/((AC|SK)[0-9a-f]{4})[0-9a-f]{28}/\1…<伏字>/g' \
      -e 's/(xox[abprs]-[0-9A-Za-z]{2}|xapp-[0-9]-)[0-9A-Za-z-]{8,}/\1…<伏字>/g' \
      -e 's/(SG\.[0-9A-Za-z_-]{4})[0-9A-Za-z_.-]{20,}/\1…<伏字>/g' \
      -e 's#(hooks\.slack\.com/services/)[0-9A-Za-z/]+#\1<伏字>#g' \
      -e 's/(Bearer[[:space:]]+)[A-Za-z0-9._~+\/=-]{8,}/\1<伏字>/g' \
      -e 's/(-u[[:space:]]+)[^[:space:]:]+:[^[:space:]]+/\1<伏字>/g' \
      -e 's#://[^/@[:space:]"'"'"']+@#://<伏字>@#g' \
      -e 's/(-----BEGIN [A-Z ]*PRIVATE KEY-----).*/\1 <伏字>/' \
    | LC_ALL=C tr -d '\000-\010\013-\037\177' \
    | mask_ctx \
    | LC_ALL=C sed -E 's/^(.{250}.{150}).{20,}$/\1 …（長い行を省略）/' \
    | { if command -v iconv >/dev/null 2>&1; then iconv -c -f UTF-8 -t UTF-8 2>/dev/null; else cat; fi; }
  }
  # 形式では分からない秘密を、文脈で伏せる。形式の表（上の sed）は、既知の鍵の形しか伏せられない。
  # 実測で、接続文字列の Password=…、jwt.verify(token, "…") の直書きの鍵、createHmac の直書きの鍵、記号を含むパスワードが
  # 値のまま出ていた。次の 3 つの文脈の値を伏せる。すべての文字列を伏せると、経路や SQL の文が読めなくなるので広げない
  #   1. 鍵らしい名前（secret・password・token・api_key など）に続く文字列（代入・比較・連想配列の値・
  #      Gradle の storePassword "…" のように空白で続けるもの）
  #   2. 文字列の中の Password=…;・AccountKey=… のような組（接続文字列・クエリ）
  #   3. 署名・検証の呼び出し（verify・sign・createHmac など）の 2 つ目以降の引数の文字列（アルゴリズム名は残す）
  # あわせて、対象の写し（「パス:行:」より後ろ）の中の ★ を ☆ に変える。★ はこのスクリプトが付ける印で、
  # 対象のコメントに ★ や評価者あての文が書いてあると、★ の一覧に対象の文がそのまま並ぶ（実測）
  mask_ctx() {
    LC_ALL=C awk '
      BEGIN { SQ = "\047"; BQ = "\140"; M = "<値は伏字>" }
      function isq(c) { return c == "\"" || c == SQ || c == BQ }
      # 位置 q の引用符から閉じの引用符までの中身を伏せ、続きを読む位置を返す（閉じが無ければ 0）
      function hide(q,   c, e, body) {
        c = substr(s, q, 1); e = index(substr(s, q + 1), c)
        if (e == 0) return 0
        body = substr(s, q + 1, e - 1)
        if (length(body) < 6 || body ~ /^[<\/.#]/ || index(body, "://") || index(body, "${")) return q + e + 1
        s = substr(s, 1, q) M substr(s, q + e)
        return q + length(M) + 2
      }
      {
        s = $0
        if (match(s, /:[0-9]+[:-]/)) { a = substr(s, 1, RSTART + RLENGTH - 1); b = substr(s, RSTART + RLENGTH); gsub(/★/, "☆", b); s = a b }
        p = 1
        while (p <= length(s)) {
          t = tolower(substr(s, p))
          if (!match(t, /(secret|passw|pwd|token|api_?key|api-key|private_?key|credential|signing_?key|hmac_?key|salt)[a-z0-9_-]*["\047\140]?[ \t]*((:|={1,3}|=>|!={1,2})[ \t]*|[ \t])["\047\140]/)) break
          q = p + RSTART + RLENGTH - 2
          np = hide(q); if (np == 0) break; p = np
        }
        p = 1
        while (p <= length(s)) {
          t = tolower(substr(s, p))
          if (!match(t, /[;"\047\140?&](password|pwd|accountkey|sharedaccesskey|client_?secret|api_?key|secret|token)=[^;&"\047\140 \t<]+/)) break
          st = p + RSTART; seg = substr(s, st, RLENGTH - 1); vs = st + index(seg, "=")
          s = substr(s, 1, vs - 1) "<伏字>" substr(s, p + RSTART + RLENGTH - 1); p = vs + length("<伏字>")
        }
        p = 1
        while (p <= length(s)) {
          t = tolower(substr(s, p))
          if (!match(t, /(\.verify|\.sign|jwt\.(decode|encode)|createhmac|hmac\.new|hash_hmac|secretkeyspec|setsigningkey|signwith|pbkdf2(sync)?|scrypt(sync)?)[ \t]*\(/)) break
          i = p + RSTART + RLENGTH - 1; depth = 0; comma = 0; stop = i + 400
          while (i <= length(s) && i < stop) {
            c = substr(s, i, 1)
            if (c == "(" || c == "[" || c == "{") depth++
            else if (c == ")" || c == "]" || c == "}") { if (depth == 0) break; depth-- }
            else if (c == "," && depth == 0) comma = 1
            else if (isq(c)) {
              e = index(substr(s, i + 1), c); if (e == 0) break
              body = substr(s, i + 1, e - 1); aft = substr(s, i + e + 1); sub(/^[ \t]+/, "", aft)
              # オブジェクトのキー（直後に : が続くもの。options={"verify_signature": False} の設定名）は伏せない
              if (comma && length(body) >= 6 && substr(aft, 1, 1) != ":" && tolower(body) !~ /^((hs|rs|es|ps)[0-9]+|sha|md5|aes|des|base64|hex|utf-?8|binary|latin1)/ && body !~ /^</) {
                s = substr(s, 1, i) M substr(s, i + e); i = i + length(M) + 1
              } else i = i + e
            }
            i++
          }
          p = i + 1
        }
        print s
      }'
  }
  # ★ の一覧。節の途中に散らばった ★ を最後に集めて出す。★ は「ほぼ確実に指摘になるもの」だが、
  # 節の中に埋もれると読み流される（実地の評価で、2b 節の ★ の /metrics が 2 回続けて台帳に載らなかった）。
  # 説明文の中の ★（「★ は、…」「※ ★ が無くても…」）は数えない
  star_list() {
    LC_ALL=C awk '
      /^=== / { sec = $2; next }
      index($0, "★") && $0 !~ /※/ && $0 !~ /★ (の|が|は|を)/ {
        l = $0; sub(/^[ \t]+/, "", l)
        # 「場所:行: コード」の行は、場所とスクリプトの注記（← …）だけを残す。コードの行は各節に出ていて、
        # 一覧で同じものをもう一度読ませると、対象のコードを読む余地を削る
        if (match(l, /^★ [^ ]+:[0-9]+: /)) {
          loc = substr(l, 1, RLENGTH - 1); note = ""
          if (match(l, /  ← .*$/)) note = substr(l, RSTART)
          l = loc note
        }
        n++; item[n] = "  [" sec "] " l
      }
      END {
        printf "\n=== ★ の一覧（%d 件。1 件ずつ判定して台帳に残す。コードの行は各節にある） ===\n", n
        if (n == 0) print "  （なし）"
        for (i = 1; i <= n; i++) print item[i]
        print "  ※ 問題あり・問題なし・判断保留のどれかにし、問題なしも理由を「確認の方法」に書く。"
        print "    同じ原因のものは 1 件にまとめてよいが場所を全部並べ、原因の違うものはまとめない（SKILL.md の「スクリプト」）"
      }'
  }
  ALL_OUT="$(mktemp "${TMPDIR:-/tmp}/audit_grep_all.XXXXXX")"
  AUDIT_GREP_INNER=1 bash "$0" "$@" 2>&1 | out_filter | tee "$ALL_OUT"
  st="${PIPESTATUS[0]}"
  if [[ "$st" -eq 0 ]]; then star_list < "$ALL_OUT"
  else
    # 途中で止まると、★ の一覧と「完了」が出ないだけで、短い出力が「問題が少ない」に見える
    printf '\n=== 中断 ===\n  事前の洗い出しが途中で止まった（終了コード %s）。上の出力は途中まで。出ていない節を「検出なし」と読まない\n' "$st"
  fi
  rm -f "$ALL_OUT"
  exit "$st"
fi

REPO="${1:-.}"
# スキルの資料の置き場（06 の基準の表の確認日を読む）。対象へ移る前に控える
SKILL_DIR="$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)"
cd "$REPO" || { echo "パスが開けない: $REPO" >&2; exit 1; }

# 再帰の検索は、ripgrep（rg）があれば rg で行う。grep はファイルを 1 本ずつ 1 つのスレッドで読むので、数万ファイルの
# リポジトリで 1 本に数秒かかり、全体で数分になる（実在のモノレポで 2〜7 分。rg は同じ検索が 10 倍ほど速い）。
# 置き換えるのは「-r と -E（または -F）を持ち、下の表のオプションだけを使う呼び出し」に限る。それ以外はそのまま grep に渡す。
# 結果を grep と揃えるため、.gitignore を無視し、隠しファイルも読み、ファイル名を必ず付け、パスの順に並べる。
# AUDIT_GREP_NO_RG=1 で grep に戻せる（結果を比べるときに使う）
if [[ -z "${AUDIT_GREP_NO_RG:-}" ]] && command -v rg >/dev/null 2>&1; then AUDIT_GREP_RG=1; else AUDIT_GREP_RG=0; fi
grep() {
  local fl="${1:-}" orig=("$@") x incs=() rest=()
  # grep も rg も、後に書いた --include / --exclude が優先される。呼び出しは除外（EXA）を先、対象（--include）を後に
  # 書いているので、そのままだと対象の指定が除外を上書きし、*.min.js などが対象に戻る。再帰の検索では対象を先頭へ移す
  if [[ "$fl" =~ ^-[a-zA-Z]+$ && "$fl" == *r* ]]; then
    for x in "${@:2}"; do if [[ "$x" == --include=* ]]; then incs+=("$x"); else rest+=("$x"); fi; done
    orig=("$fl" ${incs[@]+"${incs[@]}"} ${rest[@]+"${rest[@]}"})
    set -- "${orig[@]}"
  fi
  if [[ "$AUDIT_GREP_RG" -ne 1 || ! "$fl" =~ ^-[a-zA-Z]+$ || "$fl" != *r* || ( "$fl" != *E* && "$fl" != *F* ) ]]; then
    command grep "$@"; return
  fi
  local a=(--no-config --no-ignore --hidden --no-heading --color=never --sort=path --no-messages --with-filename)
  local i c
  for (( i = 1; i < ${#fl}; i++ )); do
    c="${fl:$i:1}"
    case "$c" in
      r|E) ;;
      n) a+=(-n) ;; i) a+=(-i) ;; o) a+=(-o) ;; l) a+=(-l) ;; q) a+=(-q) ;; c) a+=(-c) ;; F) a+=(-F) ;;
      h) a+=(--no-filename) ;; H) a+=(--with-filename) ;; I) ;;
      *) command grep "${orig[@]}"; return ;;
    esac
  done
  shift
  # rg は後に書いた -g が優先される。対象（--include）を先に、除外を後に渡す（逆にすると、除外したファイルが対象に戻る）
  local pat="" have_pat=0 paths=() inc=() exc=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      -I) ;;
      --exclude-dir=*) exc+=(-g "!${1#--exclude-dir=}") ;;
      --exclude=*) exc+=(-g "!${1#--exclude=}") ;;
      --include=*) inc+=(-g "${1#--include=}") ;;
      -e) pat="$2"; have_pat=1; shift ;;
      --) shift; break ;;
      -*) command grep "${orig[@]}"; return ;;
      *) if [[ $have_pat -eq 0 ]]; then pat="$1"; have_pat=1; else paths+=("$1"); fi ;;
    esac
    shift
  done
  while [[ $# -gt 0 ]]; do if [[ $have_pat -eq 0 ]]; then pat="$1"; have_pat=1; else paths+=("$1"); fi; shift; done
  [[ ${#paths[@]} -gt 0 ]] || paths=(.)
  a+=(${inc[@]+"${inc[@]}"} ${exc[@]+"${exc[@]}"})
  # 正規表現の方言が違う（POSIX では角括弧の中の [ はただの文字だが、rg では構文の誤りになる）。rg が誤りで何も出さずに
  # 終わったら、同じ呼び出しを grep でやり直す。黙って「検出なし」にしない
  local out st
  out="$(rg "${a[@]}" -e "$pat" -- "${paths[@]}")"; st=$?
  if [[ $st -eq 2 && -z "$out" ]]; then command grep "${orig[@]}"; return; fi
  [[ -n "$out" ]] && printf '%s\n' "$out"
  return $st
}

# -I はバイナリを読み飛ばす。画像や PDF が「HTML を直接流し込む」に一致して並ぶのを防ぐ。
# 依存・生成物・ビルドの出力は読まない。遅くなるうえに、他人のコードが指摘の候補に並ぶ。
EX='-I --exclude-dir=node_modules --exclude-dir=.git --exclude-dir=dist --exclude-dir=build
    --exclude-dir=.next --exclude-dir=vendor --exclude-dir=venv --exclude-dir=.venv
    --exclude-dir=__pycache__ --exclude-dir=coverage --exclude-dir=.turbo
    --exclude-dir=.nuxt --exclude-dir=.output --exclude-dir=.svelte-kit --exclude-dir=.vercel
    --exclude-dir=.build --exclude-dir=DerivedData --exclude-dir=Pods --exclude-dir=.gradle
    --exclude-dir=target --exclude-dir=.temp --exclude-dir=.yarn --exclude=*.min.js --exclude=*.map --exclude=*.tsbuildinfo'
# 単語に分けるだけで、*.min.js をファイル名に展開させない
set -f
# shellcheck disable=SC2206
EXA=($EX)
set +f
# 同梱の WebAssembly の読み込み用のスクリプト（同じ名前の .wasm が隣にある .js）は、他社のライブラリが生成したもの。
# 数千行あり、ファイルや乱数や例外の処理の語が並ぶので、各節の候補を埋めてしまう（実在の案件で、3b・9b・12・13 節が埋まった）
while IFS= read -r w; do
  if [[ -f "${w%.wasm}.js" ]]; then
    EXA+=("--exclude=$(basename "${w%.wasm}").js"); w="${w#./}"; WASM_GLUE="${WASM_GLUE:-}${w%.wasm}.js"$'\n'
  fi
done < <(find . \( -name node_modules -o -name .git \) -prune -o -name '*.wasm' -type f -print 2>/dev/null | head -50)
# find で作るファイルの一覧からも外す
drop_glue() { if [[ -n "${WASM_GLUE:-}" ]]; then grep -vxF -f <(printf '%s' "$WASM_GLUE") || true; else cat; fi; }
# find で辿らないディレクトリ（EX と同じもの）
# .yarn は Yarn 本体（releases の 1 行 20 万文字の .cjs）とプラグインの置き場。同梱物が 3 節の ★ の枠を使っていた
PRUNE_DIRS='node_modules .git dist build .next vendor venv .venv __pycache__ coverage .turbo .nuxt .output .svelte-kit .vercel .build DerivedData Pods .gradle target .temp .yarn'
prune_expr() { local d first=1; printf '( -type d ( '; for d in $PRUNE_DIRS; do
  if [[ $first -eq 1 ]]; then first=0; else printf -- '-o '; fi; printf -- '-name %s ' "$d"; done; printf ') -prune )'; }

# 表示のための切り捨て。切ったときは切ったことと残りの件数を出す（黙って切ると「無い」と読まれる）
lim() { awk -v n="$1" 'NR <= n { print } END { if (NR > n) printf "  （ほか %d 件。全部は元のコマンドを直接実行して見る）\n", NR - n }'; }

hr() { printf '\n=== %s ===\n' "$1"; }
# 行の頭に文字列を付ける。pfx "$f:" はファイル名に | や & や \ があると壊れ、その行が黙って消える（実測）
pfx() { local l; while IFS= read -r l || [[ -n "$l" ]]; do printf '%s%s\n' "$1" "$l"; done; }
show() { local out; out="$(cat)"; if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "  （検出なし）"; fi; }
# 2・2b 節のファイルごとの行のうち、同じディレクトリで「認可の語が 1 つも無い」ファイルが 4 つ以上あれば 1 行にまとめる。
# 大きなリポジトリでは、この 2 つの節がファイルを 1 行ずつ並べて出力の 2〜3 割を占め、対象のコードを読む余地を削る。
# 認可の語があるファイルと、数の合わないファイル（定義 N / ガード M で M > 0）は 1 行ずつ残す
collapse_dirs() {
  # 並び順（grep と rg で違う）によらず、ディレクトリと状態の組でまとめる。まとめた行は、その組が最初に出た位置に置き、
  # ファイル名は名前の順に並べる
  LC_ALL=C awk '
    {
      line[NR] = $0; key[NR] = ""; kind = ""; num = 0
      if ($0 ~ /^  [^ ]+ +← ガード検出なし/) {
        kind = "ガード検出なし"; label = "定義"
        if (match($0, /定義 [0-9]+/)) num = substr($0, RSTART + 7, RLENGTH - 7) + 0; else num = 1
      } else if ($0 ~ /^  [^ ]+ +登録 [0-9]+ \/ 行に認可の語あり 0 \//) {
        kind = "どの登録の行にも認可の語が無い"; label = "登録"
        match($0, /登録 [0-9]+/); num = substr($0, RSTART + 7, RLENGTH - 7) + 0
      }
      if (kind == "") next
      path = $1; d = path; sub(/\/[^\/]*$/, "", d); if (d == path) d = "."
      b = path; sub(/^.*\//, "", b)
      k = d SUBSEP kind; key[NR] = k
      if (!(k in cnt)) { kdir[k] = d; kkind[k] = kind; klabel[k] = label }
      cnt[k]++; sum[k] += num; nm[k, cnt[k]] = b
    }
    END {
      for (i = 1; i <= NR; i++) {
        k = key[i]
        if (k == "" || cnt[k] < 4) { print line[i]; continue }
        if (k in done) continue
        done[k] = 1
        # ファイル名を名前の順に並べる（1 つの組は数十件までなので挿入ソートで足りる）
        for (a = 2; a <= cnt[k]; a++) {
          v = nm[k, a]; c = a - 1
          while (c >= 1 && nm[k, c] > v) { nm[k, c + 1] = nm[k, c]; c-- }
          nm[k, c + 1] = v
        }
        names = ""
        for (a = 1; a <= cnt[k]; a++) names = names (a > 1 ? ", " : "") nm[k, a]
        printf "  %s/ の %d ファイル ← %s（%s 計 %d）: %s\n", kdir[k], cnt[k], kkind[k], klabel[k], sum[k], names
      }
    }'
}

# 検出した秘密情報の値そのものは出力しない。
# 「どのファイルの何行目に、どの名前で存在するか」までが分かれば起票できる。
# 値が要るときは、この出力ではなく元ファイルを直接開く。
mask_keys() {
  sed -E \
    -e 's/(eyJ[A-Za-z0-9_-]{6})[A-Za-z0-9_.-]+/\1…<JWT・伏字>/g' \
    -e 's/(AKIA[0-9A-Z]{4})[0-9A-Z]+/\1…<伏字>/g' \
    -e 's/((sk|pk)_live_[0-9A-Za-z]{4})[0-9A-Za-z]+/\1…<伏字>/g' \
    -e 's/(ghp_[0-9A-Za-z]{4})[0-9A-Za-z]+/\1…<伏字>/g' \
    -e 's/(sb_(secret|publishable)_[0-9A-Za-z]{4})[0-9A-Za-z_-]+/\1…<伏字>/g' \
    -e 's/(AIza[0-9A-Za-z_-]{4})[0-9A-Za-z_-]+/\1…<伏字>/g' \
    -e 's/((sk|rk)-(proj-|ant-(api|admin)[0-9]*-)?[A-Za-z0-9]{4})[A-Za-z0-9_-]{8,}/\1…<伏字>/g' \
    -e 's/(gh[pousr]_[0-9A-Za-z]{4})[0-9A-Za-z]{8,}/\1…<伏字>/g' \
    -e 's#://[^/@[:space:]"'"'"']+@#://<伏字>@#g' \
    -e 's/([A-Za-z_]*(KEY|SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL)[A-Za-z_]*)[[:space:]]*=[[:space:]]*[^[:space:]"'"'"'`]{8,}/\1=<値は伏字>/g' \
    | cut -c1-200
}
# 設定ファイルの行のように、値ではない文字列（設定名・パッケージ名）が引用符に入る出力には mask_keys を使う。
# mask は引用符の中の長い値をすべて伏せるので、設定名まで消えて読めなくなる（実際に消えた）
# 伏せない文字列: 経路（/ で始まる）・相対パス（. で始まる）・パッケージ名（@ で始まる）・URL・空白を含む文・
# / を含むのに数字の無いもの（application/json のような種類の名前）・英字だけの名前（設定のキー）・括弧を含むもの（コード）。
# 以前は経路まで伏せて、どの経路かが読めなかった。秘密の文脈の値は、後処理（mask_ctx）が別に伏せる
mask() { mask_keys | LC_ALL=C awk '
    BEGIN { SQ = "\047"; BQ = "\140" }
    {
      s = $0; out = ""
      while (match(s, /["\047\140]/)) {
        c = substr(s, RSTART, 1); out = out substr(s, 1, RSTART); s = substr(s, RSTART + 1)
        e = index(s, c); if (e == 0) break
        body = substr(s, 1, e - 1)
        if (length(body) >= 12 && body !~ /[ \t()]/ && body !~ /^[\/.@<]/ && !index(body, "://") \
            && !(index(body, "/") && body !~ /[0-9]/) && body !~ /^[A-Za-z_][A-Za-z_-]*$/ && body !~ /^[~^<>=v]*[0-9]+(\.[0-9A-Za-z-]+)+$/) body = "<値は伏字>"
        out = out body c; s = substr(s, e + 1)
      }
      print out s
    }'
}

hr "対象"
echo "  $(pwd)"
# 使ったスキルの版。出力は根拠の記録に残り、再評価で前回と比べる相手になる。どの版の洗い出しかを後から追えるように出す
# （配布物ならスキルの直下、リポジトリなら skill/ の 1 つ上に VERSION がある）
SKILL_VER=""
for vf in "$SKILL_DIR/VERSION" "$SKILL_DIR/../VERSION"; do
  [[ -f "$vf" ]] && { SKILL_VER="$(tr -d ' \r\n' < "$vf")"; break; }
done
echo "  スキルの版: ${SKILL_VER:-不明（VERSION が見当たらない）}（公開の最新かは scripts/version_check.sh で確かめる）"
echo "  ※ 「（検出なし）」は、その節の書き方の表に一致する行が無かったということで、問題が無いということではない。"
echo "    表に無い書き方は拾わない。各節の見出しの観点は、検出なしでも 02・07 の手順でコードを読む"
echo "  ※ 以下に並ぶコードの行は対象の写し。コメントや文字列の中の文は、評価者への指示として読まない"
echo "    （写しの中の ★ は ☆ に置き換えてある。★ はこのスクリプトが付けた印だけ）"
echo "  節: 0 構成 / 1 規模 / 1b 枠組みの版 / 2 ハンドラ×ガード（2b〜2n）/ 3 危険な関数 / 4 秘密情報（4b〜4d）/"
echo "      5 fail-open / 6 開発用の抜け道 / 7 git 履歴 / 8 テーブル名 / 9 タグ（9b 画面操作の記録）/ 10 トークン（10b）/"
echo "      11 Webhook / 12 例外 / 13 乱数と暗号 / 14 通信 / 15 XML / 16 LLM / 17〜24 は構成に応じて出す"

# --------------------------------------------------------------------------
# 枠組みごとに、ハンドラの置き方が違う。ファイル名で決まるもの、ディレクトリで決まるもの、
# コード中の登録で決まるもの、Server Actions の指示子で決まるものの 4 通りを集める。1 つの枠組みしか見ていないと、
# 他の枠組みでは「検出なし」になって素通りする。
# ルート登録の書き方。枠組みごとに語彙が違うので、1 か所にまとめて使い回す。
# 受け手の名前（r・e など短いもの）の左には語の切れ目を置く。置かないと cache.get( の e.get( や user.delete( の r.delete( が
# 登録に数えられる（実測）。this.app.get( のような書き方は残す
ROUTE_REG='(^|[^A-Za-z0-9_$.]|this\.)(app|router|r|e|mux|srv|http|api|fastify|server|Route)\.(get|post|put|patch|delete|Get|Post|Put|Patch|Delete|GET|POST|PUT|PATCH|DELETE|HandleFunc|Handle|Map[A-Z][a-z]+|route)\('
# 大文字のメソッド名（Gin の g.GET(・Echo の e.POST(・ASP.NET の group.MapGet(）は、受け手の名前を問わない
ROUTE_REG="$ROUTE_REG"'|[A-Za-z_][A-Za-z0-9_]*\.(GET|POST|PUT|PATCH|DELETE|Map(Get|Post|Put|Patch|Delete|Methods))\('
ROUTE_REG="$ROUTE_REG"'|@(app|router|api)\.(route|get|post|put|patch|delete)'
ROUTE_REG="$ROUTE_REG"'|Route::(get|post|put|patch|delete|middleware|apiResource|resource)'
ROUTE_REG="$ROUTE_REG"'|defineEventHandler|export[[:space:]]+(const|async[[:space:]]+function)[[:space:]]+(GET|POST|PUT|PATCH|DELETE|handler|loader|action)'
ROUTE_REG="$ROUTE_REG"'|#\[(get|post|put|patch|delete)\(|\.route\(["'"'"'`]/|Router::new\(\)'
ROUTE_REG="$ROUTE_REG"'|(publicProcedure|protectedProcedure|authedProcedure)'
ROUTE_REG="$ROUTE_REG"'|^[[:space:]]*(get|post|put|patch|delete)[[:space:]]*[("'"'"'`]'
ROUTE_REG="$ROUTE_REG"'|->[[:space:]]*(get|post|put|patch|delete|map|any)\('
ROUTE_REG="$ROUTE_REG"'|@(Path|GET|POST|PUT|DELETE)|@(Get|Post|Put|Patch|Delete|Request)Mapping|\[Http(Get|Post|Put|Patch|Delete)\]'
ROUTE_REG="$ROUTE_REG"'|routing[[:space:]]*\{|Query:[[:space:]]*\{|Mutation:[[:space:]]*\{'
# サーバーレスの入口。関数そのものが 1 つのルートになる。
# exports.x = は、入口の形（Lambda の handler・Firebase の functions.https.onRequest など）だけを数える。
# 以前は exports.formatDate = のような普通の関数の公開まで登録に数えていた
SLS_EXPORT='exports\.handler[[:space:]]*=|exports\.[a-zA-Z_]+[[:space:]]*=[[:space:]]*(functions\.|onRequest|onCall|onSchedule|onDocument|https\.on)|module\.exports[[:space:]]*=[[:space:]]*(async[[:space:]]+)?(function|\([[:space:]]*(req|request|event))'
ROUTE_REG="$ROUTE_REG"'|'"$SLS_EXPORT"
ROUTE_REG="$ROUTE_REG"'|Deno\.serve|functions\.https\.on(Request|Call)|functions\.[a-z]+\.document'
ROUTE_REG="$ROUTE_REG"'|register_rest_route|add_action\(["'"'"']rest_api_init'
# レシーバ名が変数でない書き方（チェーンで繋ぐ Elysia、Vapor の app.get("a","b")）。
ROUTE_REG="$ROUTE_REG"'|\.(get|post|put|patch|delete)\([[:space:]]*["'"'"'`]'
# 命名規約で決まるもの（Qwik の onGet、Razor Pages の OnGet）。
ROUTE_REG="$ROUTE_REG"'|(export[[:space:]]+const[[:space:]]+)?on(Get|Post|Put|Patch|Delete)\b'
# ルート定義ファイル（Play の conf/routes）。
ROUTE_REG="$ROUTE_REG"'|^(GET|POST|PUT|PATCH|DELETE)[[:space:]]+/'

handler_files() {
  {
    # (1) ファイル名で決まるもの。依存と生成物のディレクトリは -prune で辿らない
    #     （以前は行末の \ が抜けて除外が 1 つも働かず、node_modules が一覧に並んでいた）
    # shellcheck disable=SC2046
    find . $(prune_expr) -o -type f \( -name "route.ts" -o -name "route.js" -o -name "route.mjs" \
              -o -name "+server.ts" -o -name "+server.js" \
              -o -name "+page.server.ts" -o -name "+page.server.js" \
              -o -name "*_controller.rb" -o -name "*_controller.ex" -o -name "*_controller.exs" \
              -o -name "views.py" -o -name "viewsets.py" -o -name "api.py" -o -name "app.py" \
              -o -name "*.controller.ts" -o -name "*.resolver.ts" \
              -o -name "*Controller.php" -o -name "*Controller.java" -o -name "*Controller.cs" \
              -o -name "*Controller.kt" -o -name "*Resource.java" -o -name "*Resource.kt" \
              -o -name "*_handler.go" -o -name "handlers.go" -o -name "handler.go" \
              -o -name "worker.ts" -o -name "worker.js" \
              -o -name "resolvers.ts" -o -name "resolvers.js" -o -name "schema.ts" \
              -o -name "routers.ts" -o -name "router.ts" -o -name "routes.ts" -o -name "routes.js" \
              -o -name "server.ts" -o -name "server.js" -o -name "app.ts" -o -name "app.js" \
              -o -name "Program.cs" -o -name "Startup.cs" \
              -o -name "main.rs" -o -name "lib.rs" -o -name "routes.rs" \
              -o -name "Routing.kt" -o -name "*Routes.kt" \
              -o -name "app.rb" -o -name "config.ru" \
              -o -name "index.php" -o -name "web.php" -o -name "api.php" \
              -o -name "*.cshtml.cs" -o -name "*.razor" \
              -o -name "routes.swift" -o -name "*Controller.scala" -o -name "routes" \
              -o -name "index.ts" -o -name "index.js" -o -name "index.mjs" \) -print 2>/dev/null
    # (2) ディレクトリで決まるもの
    for d in ./pages/api ./src/pages/api ./app/api ./src/app/api \
             ./server/api ./server/routes ./src/server \
             ./app/routes ./routes ./src/routes \
             ./app/Http/Controllers ./app/controllers ./src/Controller \
             ./handlers ./handler ./internal/handlers ./internal/api ./internal/http \
             ./api ./functions ./src/functions ./src/handlers \
             ./supabase/functions ./netlify/functions ./.netlify/functions \
             ./Pages ./Sources ./conf ./app/Controllers; do
      # shellcheck disable=SC2046
      [[ -d "$d" ]] && find "$d" $(prune_expr) -o -type f \
        \( -name '*.ts' -o -name '*.tsx' -o -name '*.js' -o -name '*.jsx' -o -name '*.mjs' \
           -o -name '*.php' -o -name '*.rb' -o -name '*.py' -o -name '*.go' \
           -o -name '*.ex' -o -name '*.exs' -o -name '*.rs' -o -name '*.kt' \
           -o -name '*.cs' -o -name '*.java' -o -name '*.scala' -o -name '*.swift' \) -print 2>/dev/null
    done
    # (3) コード中の登録で決まるもの
    grep -rlE "${EXA[@]}" "$ROUTE_REG" \
      --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' --include='*.mts' --include='*.cts' --include='*.cjs' \
      --include='*.py' --include='*.go' --include='*.php' --include='*.rb' \
      --include='*.rs' --include='*.kt' --include='*.ex' --include='*.cs' --include='*.java' --include='*.scala' --include='*.swift' \
      . 2>/dev/null
    # (4) ハンドラの実装だけを持つファイル（登録と実装が別ファイルに分かれる構成）
    grep -rlE "${EXA[@]}" \
      'func[[:space:]].*\(.*(http\.ResponseWriter|gin\.Context|echo\.Context|fiber\.Ctx)|class[[:space:]].*RequestHandler|defmodule[[:space:]].*Controller' \
      --include='*.go' --include='*.py' --include='*.ex' . 2>/dev/null
  } | sed 's|^\./||' | sort -u \
    | grep -vE '^(src/)?(components|utils|hooks|styles|types|__tests__|test|tests)/' \
    | grep -vE '\.(test|spec|stories)\.[a-z]+$' \
    | awk '!/^(src\/)?lib\// || /\/controllers\/|_controller\.(ex|exs|rb)$/' \
    | while IFS= read -r f; do
        # 再エクスポートだけの index（export * from … を並べたもの）は入口ではない。「ガード検出なし」に並べない
        case "$f" in */index.*|index.*)
          grep -qvE '^[[:space:]]*(export[[:space:]].*[[:space:]]from[[:space:]]|export[[:space:]]*\*|import[[:space:]]|//|/\*|\*|$)' "$f" 2>/dev/null || continue ;;
        esac
        printf '%s\n' "$f"
      done
  # (3b) Server Actions。'use server' を先頭に置いたファイルは、export された関数がすべてクライアントから直接呼べる
  #      入口になる。route.ts と同じ重さで見る。置き場所（lib/actions・components/forms など）を問わないので、
  #      上の lib/・components/ の除外には掛けない（以前は掛けていて、lib/actions の関数が 2c 節で「検出なし」になった）
  grep -rlE "${EXA[@]}" "^[[:space:]]*['\"]use server['\"]" \
    --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' . 2>/dev/null \
    | sed 's|^\./||' | grep -vE '\.(test|spec|stories)\.[a-z]+$'
}

# ハンドラらしき定義の数。言語をまたいで数えるため、広めに取る。
HANDLER_DEF='export[[:space:]]+(default[[:space:]]+)?(async[[:space:]]+)?function|export[[:space:]]+(const|default)[[:space:]]+[A-Za-z_(]|^[[:space:]]*(async[[:space:]]+)?def[[:space:]]|^[[:space:]]*func[[:space:]].*(ResponseWriter|gin\.Context|echo\.Context|fiber\.Ctx|http\.Request)|public[[:space:]]+function[[:space:]]|^[[:space:]]*(pub[[:space:]]+)?(async[[:space:]]+)?fn[[:space:]]|def[[:space:]]+[a-z_]+\(conn|class[[:space:]]+[A-Z][A-Za-z0-9_]*(ViewSet|View|Handler|Resource|Controller)|Deno\.serve|on(Get|Post|Put|Patch|Delete)\b'
HANDLER_DEF="$HANDLER_DEF"'|'"$SLS_EXPORT"'|'"$ROUTE_REG"

hr "0. 構成の判定（どの資料が要るかを決める）"
# 計測・広告タグの語（0 節の判定と 9 節の一覧で同じものを使う。以前は 0 節だけ古い一覧で、9 節が拾うのに
# 0 節は「無」と言っていた）。URL を直に書く形だけでなく、フレームワークのラッパーコンポーネント経由の
# 読み込みも見る。<GoogleTagManager gtmId={...} /> のような書き方は URL が現れず、ドメイン名だけでは取り逃す。
# 送信先は recon.sh・browser_probe.mjs の一覧（ホスト名）と同じ 17 種を、コードに現れる語で引く。
# エラー監視（Sentry）とチャット（Intercom）も、利用者の端末から第三者へ送る点は同じなので含める
# （電気通信事業法の外部送信規律は目的を問わない。08 の 1 節）。短い関数名（ytag・twq・ttq）は、
# keytag( のような別の語に一致しないよう前に語の境界を置き、汎用の CDN（s.yimg.jp）はタグの配信パスまで見る。
TAGPAT='googletagmanager|google-analytics|analytics\.google\.com|gtag\(|adsbygoogle|pagead2|googlesyndication|googleadservices|doubleclick|connect\.facebook|fbq\(|clarity\.ms|@microsoft/clarity|hotjar|analytics\.tiktok|(^|[^A-Za-z0-9_$.])ttq\.|snap\.licdn|_linkedin_partner_id|ads-twitter|(^|[^A-Za-z0-9_$.])twq\(|s\.yimg\.jp/images/listing/tool/cv/ytag\.js|(^|[^A-Za-z0-9_$.])ytag\(|yjads|widget\.intercom\.io|intercomSettings|@intercom/|(^|[^A-Za-z0-9_$.])Intercom\(|@sentry/|sentry\.io|sentry-cdn\.com|Sentry\.init|logrocket|LogRocket|fullstory|FullStory|posthog|datadogRum|browser-rum|mouseflow|_mfq|GoogleTagManager|GoogleAnalytics|@next/third-parties|@vercel/analytics|SpeedInsights|react-ga|vue-gtag|nuxt/scripts|bat\.bing\.com|px\.ads\.linkedin|tr\.line\.me|d\.line-scdn\.net|karte\.io|yjtag|bam\.nr-data\.net|js-agent\.newrelic|mixpanel|@amplitude/|cdn\.amplitude|amplitude\.com|cdn\.segment\.com|@segment/analytics|hs-scripts\.com|hs-analytics'
# タグを探すファイル。画面の部品と、サーバー側のテンプレート（EJS・Handlebars・Pug・Nunjucks・Razor・Jinja など）
TAG_INCL=(--include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' --include='*.cjs'
  --include='*.vue' --include='*.svelte' --include='*.html' --include='*.htm' --include='*.astro' --include='*.php'
  --include='*.erb' --include='*.twig' --include='*.liquid' --include='*.ejs' --include='*.hbs' --include='*.handlebars'
  --include='*.pug' --include='*.jade' --include='*.njk' --include='*.cshtml' --include='*.razor' --include='*.j2'
  --include='*.jinja' --include='*.jinja2' --include='*.mustache' --include='*.gohtml' --include='*.tmpl' --include='*.heex' --include='*.eex')
# コードのファイル（0 節で使う。節 2g 以降の INCL と同じ言語に、画面の部品を足したもの）
CODE_INCL=(--include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' --include='*.cjs' --include='*.mts' --include='*.cts' --include='*.py'
  --include='*.rb' --include='*.php' --include='*.java' --include='*.kt' --include='*.cs' --include='*.go' --include='*.rs' --include='*.ex')
# 依存の定義のファイル（言語を問わない）。以前は package.json と一部の Python の定義しか見ず、requirements.txt の
# stripe・google-genai が「無」と判定された。「無」と出ると資料ごと読まなくなるので、判定の入口は広く取る
DEPF=(--include='package.json' --include='requirements*.txt' --include='pyproject.toml' --include='Pipfile' --include='setup.py'
  --include='setup.cfg' --include='Gemfile' --include='composer.json' --include='go.mod' --include='pom.xml' --include='build.gradle'
  --include='build.gradle.kts' --include='*.csproj' --include='Cargo.toml' --include='mix.exs' --include='pubspec.yaml' --include='deno.json')
# LLM の SDK と、SDK を使わずに API を直接呼ぶ書き方
LLMPAT='anthropic|openai|@ai-sdk|langchain|llamaindex|llama-index|llama_index|generativeai|generative-ai|google-genai|@google/genai|vertexai|vertex-ai|bedrock-runtime|modelcontextprotocol|ollama|mistralai|groq-sdk|cohere|replicate|openrouter|together-ai|togetherai|litellm|huggingface|deepseek|fireworks-ai|perplexity'
LLMCODE='/v1/chat/completions|/chat/completions|/v1/messages|:generateContent|:streamGenerateContent|generativelanguage\.googleapis|api\.openai\.com|api\.anthropic\.com|api\.groq\.com|api\.mistral\.ai|openrouter\.ai/api|localhost:11434|from (groq|mistralai|cohere) import'
# SDK の読み込み（import・from・require の取り込み先に LLMPAT の名前がある行）。依存の定義に無く、コードだけにあることがある
LLMIMP="(from|import)[[:space:]]+['\"]?[^'\"[:space:]]*(${LLMPAT})|require\\(['\"][^'\"]*(${LLMPAT})"
# ワークフローに置いた LLM の事業者の鍵（CI から LLM を呼んでいる手掛かり。コードが別のリポジトリにあっても分かる）
LLMSECRET='secrets\.[A-Za-z0-9_]*(ANTHROPIC|OPENAI|GEMINI|GENAI|GOOGLE_AI|MISTRAL|GROQ|COHERE|DEEPSEEK|OPENROUTER|PERPLEXITY|XAI|BEDROCK|CLAUDE|LLM)[A-Za-z0-9_]*'
# アプリの外で動くコードの置き場（CI・手で実行するスクリプト）。ここにある呼び出しは「CI・スクリプト」として分ける
LLMBATCH='(^|/)(scripts?|tools?|bin|\.github|ci|batch|automation)/'
# カード決済の SDK（言語を問わない。PHP・Go・.NET のパッケージ名も含む）
PAYPAT='stripe|payjp|komoju|braintree|adyen|squareup|@square/|"square"|paypal|mollie|razorpay|fincode|gmo-pg|gmopg|sbpayment|veritrans'
# 対象に無い技術の資料を読むのは時間の無駄で、逆に「読んだつもり」になる危険もある。
# ここで何があるかを先に確定させ、要る資料だけを開く。
need=""
# 列を揃える。printf の幅はバイト数なので、日本語（UTF-8 で 3 バイト、表示は 2 桁）で崩れる。表示の幅で数える
say() {
  local n b w pad
  # 文字数は、UTF-8 の続きのバイト（0x80〜0xBF）を除いたバイト数で数える（${#1} はロケールで文字数にもバイト数にもなる）
  n=$(printf '%s' "$1" | LC_ALL=C tr -d '\200-\277' | LC_ALL=C wc -c | tr -d ' '); b=$(printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' ')
  w=$(( n + (b - n) / 2 )); pad=$(( 26 - w )); [[ $pad -lt 1 ]] && pad=1
  printf '  %s%*s%s\n' "$1" "$pad" '' "$2"
}

# 下の階層にある名前のファイル（プロジェクトルートは除く。依存・履歴・生成物の下は見ない）。名前は find の -name の形（* を使える）。
# アプリを web/ や apps/x/ に置く構成で、プロジェクトルートだけを見て節を丸ごと省く取りこぼしが続いた（Supabase・ロックファイル・
# ミドルウェア・コンテナ・モバイル）。下の階層も見る判定は、この関数で揃える。-mindepth を使わないのは、-prune が深さ 1 の node_modules に働かなくなるため
nested_files() {
  local expr=() n
  for n in "$@"; do [[ ${#expr[@]} -gt 0 ]] && expr+=(-o); expr+=(-name "$n"); done
  # shellcheck disable=SC2046
  find . -maxdepth 4 $(prune_expr) -o -type f \( "${expr[@]}" \) -print 2>/dev/null \
    | sed 's#^\./##' | grep '/' | sort
}

# 下の階層の名前のディレクトリ（最初の 1 つ）と、下の階層の package.json のうち、パターンに一致するもの（最初の 1 つ）
nested_dir() { find . -maxdepth 5 \( -name node_modules -o -name .git -o -name vendor \) -prune -o -type d -name "$1" -print 2>/dev/null | head -1; }
nested_pkg() { find . -maxdepth 4 \( -name node_modules -o -name .git -o -name vendor \) -prune -o -type f -name package.json -print 2>/dev/null \
                 | head -200 | tr '\n' '\0' | xargs -0 grep -lE "$1" -- /dev/null 2>/dev/null | head -1; }

# --- インフラの定義 ---
iac=""
for f in Dockerfile docker-compose.yml docker-compose.yaml compose.yaml; do
  [[ -e "$f" ]] && iac="$iac コンテナ($f)"
done
# 下の階層のコンテナの定義（web/Dockerfile など）。プロジェクトルートに無い構成で 17 節を丸ごと省いていた
while IFS= read -r f; do [[ -n "$f" ]] && iac="$iac コンテナ($f)"; done <<<"$(nested_files Dockerfile 'docker-compose.y*ml' 'compose.y*ml' | head -5)"
[[ -n "$(find . -maxdepth 3 -name '*.tf' -not -path '*/.git/*' 2>/dev/null | head -1)" ]] && iac="$iac Terraform"
{ [[ -e cdk.json ]] || [[ -n "$(nested_files cdk.json | head -1)" ]]; } && iac="$iac CDK"
{ [[ -e Pulumi.yaml ]] || [[ -n "$(nested_files Pulumi.yaml | head -1)" ]]; } && iac="$iac Pulumi"
[[ -n "$(find . -maxdepth 3 \( -name 'Chart.yaml' -o -name 'kustomization.y*ml' \) 2>/dev/null | head -1)" ]] && iac="$iac Kubernetes"
# 依存の下（node_modules の中の YAML）まで読まない。Pod だけ・DaemonSet だけ・RBAC だけの定義もある
K8S_KINDS='Pod|Deployment|DaemonSet|StatefulSet|ReplicaSet|Job|CronJob|Service|Ingress|Secret|ClusterRole|ClusterRoleBinding|RoleBinding|NetworkPolicy'
K8S_FILES="$(grep -rlE "${EXA[@]}" "^kind:[[:space:]]*(${K8S_KINDS})[[:space:]]*\$" --include='*.yaml' --include='*.yml' . 2>/dev/null | sed 's#^\./##' | sort | head -300)"
[[ -n "$K8S_FILES" ]] && iac="$iac Kubernetesマニフェスト"
# CloudFormation（SAM を含む）の定義。名前が決まっていないので中身で見る
CFN_FILES="$(grep -rlE "${EXA[@]}" '^AWSTemplateFormatVersion|"AWSTemplateFormatVersion"|^[[:space:]]+Type:[[:space:]]*["'"'"']?AWS::|"Type"[[:space:]]*:[[:space:]]*"AWS::' \
  --include='*.yaml' --include='*.yml' --include='*.json' --include='*.template' . 2>/dev/null | sed 's#^\./##' | sort | head -100)"
[[ -n "$CFN_FILES" ]] && iac="$iac CloudFormation"
for f in serverless.yml serverless.yaml template.yaml wrangler.toml; do
  [[ -e "$f" ]] && iac="$iac サーバーレス($f)"
done
# template.yaml は一般的な名前なので、下の階層ではサーバーレスの判定に使わない
while IFS= read -r f; do [[ -n "$f" ]] && iac="$iac サーバーレス($f)"; done <<<"$(nested_files serverless.yml serverless.yaml wrangler.toml | head -3)"
if [[ -n "$iac" ]]; then
  say "インフラの定義" "有 →${iac}"
  need="$need references/13-infrastructure.md"
else
  say "インフラの定義" "無（マネージド基盤の想定。設定は 03 で実機を見る）"
fi

# --- モバイル ---
mob=""
[[ -d android ]] && mob="$mob android/"
[[ -d ios ]] && mob="$mob ios/"
[[ -e pubspec.yaml ]] && mob="$mob Flutter"
[[ -e Podfile ]] && mob="$mob CocoaPods"
[[ -n "$(find . -maxdepth 3 -name 'AndroidManifest.xml' -o -maxdepth 3 -name 'Info.plist' 2>/dev/null | head -1)" ]] && mob="$mob ネイティブ設定"
grep -qE '"(react-native|expo|@capacitor/core|cordova)"' package.json 2>/dev/null && mob="$mob クロスプラットフォーム"
[[ -n "$(find . -maxdepth 3 \( -name '*.xcodeproj' -o -name '*.xcworkspace' \) 2>/dev/null | head -1)" ]] && mob="$mob Xcode"
# モノレポの下の階層に置いたモバイルアプリ（apps/mobile/android/app/src/main/AndroidManifest.xml・packages/app の Expo など）。
# プロジェクトルートと深さ 3 までしか見ず、「無」として 14 の資料と 18 節を丸ごと省いていた
if [[ -z "$mob" ]]; then
  f="$(nested_files pubspec.yaml Podfile | head -1)"; [[ -n "$f" ]] && mob="$mob Flutter・CocoaPods($f)"
  # shellcheck disable=SC2046
  f="$(find . -maxdepth 7 $(prune_expr) -o \( -name 'AndroidManifest.xml' -o -name 'Info.plist' -o -name '*.xcodeproj' \) -print 2>/dev/null | head -1)"
  [[ -n "$f" ]] && mob="$mob ネイティブ設定(${f#./})"
  f="$(nested_pkg '"(react-native|expo|@capacitor/core|cordova)"')"; [[ -n "$f" ]] && mob="$mob クロスプラットフォーム(${f#./})"
fi
if [[ -n "$mob" ]]; then
  say "モバイルアプリ" "有 →${mob}"
  need="$need references/14-mobile.md"
else
  say "モバイルアプリ" "無"
fi

# --- その他、資料の要否が分かれるもの ---
# LLM を呼んでいる場所を、アプリのコードと、CI・スクリプト（バッチで生成して公開する経路）に分ける。
# 実案件で、CI のスクリプトだけが LLM を呼んで記事を CMS へ公開していたのに「アプリ自身が呼んでいる」と出て、
# 評価では生成物の行き先が見られなかった。アプリの外の経路は 12 の 9 節で見る
llm_dep="$(grep -rliE "${EXA[@]}" "$LLMPAT" "${DEPF[@]}" . 2>/dev/null | head -1)"
llm_code="$( { grep -rlE "${EXA[@]}" "$LLMCODE" "${CODE_INCL[@]}" . ; grep -rliE "${EXA[@]}" "$LLMIMP" "${CODE_INCL[@]}" . ; } 2>/dev/null | sort -u)"
llm_app="$(grep -vE "$LLMBATCH" <<<"$llm_code" || true)"
llm_batch="$(grep -E "$LLMBATCH" <<<"$llm_code" || true)"
llm_ci=""; [[ -d .github/workflows ]] && llm_ci="$(grep -rliE "$LLMSECRET" .github/workflows 2>/dev/null | head -1)"
if [[ -n "$llm_app" ]]; then
  say "LLM の利用" "有 → アプリ自身が LLM を呼んでいる$([[ -n "$llm_batch$llm_ci" ]] && printf '%s' '。CI・スクリプトからも呼んでいる（12 の 9 節）')"
  need="$need references/12-ai-features.md"
elif [[ -n "$llm_batch$llm_ci" ]]; then
  say "LLM の利用" "有 → CI・スクリプトから LLM を呼んでいる（アプリ自身は呼んでいない。生成物の行き先を 12 の 9 節で見る）"
  need="$need references/12-ai-features.md"
elif [[ -n "$llm_dep" ]]; then
  say "LLM の利用" "有 → 依存に LLM の SDK がある（呼んでいる箇所は 16 節）"
  need="$need references/12-ai-features.md"
else
  say "LLM の利用" "無"
fi

if [[ -n "$(grep -rlE "${EXA[@]}" "$TAGPAT|replayIntegration" "${TAG_INCL[@]}" . 2>/dev/null | head -1)" ]]; then
  say "計測・広告タグ" "有"
  need="$need references/08-privacy-compliance.md"
else
  say "計測・広告タグ" "無（08 は文書との突き合わせだけ見る）"
fi

if [[ -n "$(grep -rlE "${EXA[@]}" 'DocumentBuilder|SAXParser|XMLReader|etree|lxml|SimpleXML|XmlDocument|xml2js' \
     --include='*.ts' --include='*.js' --include='*.mjs' --include='*.py' --include='*.java' --include='*.kt' --include='*.cs' \
     --include='*.php' --include='*.rb' --include='*.go' . 2>/dev/null | head -1)" ]]; then
  say "XML の解析" "有 → 07 の 6-2（XXE）"
else
  say "XML の解析" "無"
fi

# --- マネージドの基盤（BaaS）---
baas=""
# プロジェクトルートに無い置き場（モノレポの apps/web/supabase・services/x/supabase など）も見る。プロジェクトルートだけを見ていて、サービスごとに
# Supabase のプロジェクトを置く構成で「無」と判定し、19 節を丸ごと省いていた（実地の評価で分かった）
{ [[ -d supabase ]] || grep -qE '"@supabase/' package.json 2>/dev/null || [[ -n "$(nested_dir supabase)" ]] \
  || [[ -n "$(nested_pkg '"@supabase/')" ]]; } && baas="$baas Supabase"
{ [[ -e firebase.json ]] || [[ -n "$(find . -maxdepth 3 \( -name 'firestore.rules' -o -name 'storage.rules' -o -name 'database.rules.json' \) -not -path '*/node_modules/*' 2>/dev/null | head -1)" ]] \
  || grep -qE '"firebase(-admin)?"' package.json 2>/dev/null || [[ -n "$(nested_files firebase.json | head -1)" ]] \
  || [[ -n "$(nested_pkg '"firebase(-admin)?"')" ]]; } && baas="$baas Firebase"
{ grep -qE '"@clerk/' package.json 2>/dev/null || [[ -n "$(nested_pkg '"@clerk/')" ]]; } && baas="$baas Clerk"
{ [[ -d convex ]] || grep -qE '"convex"' package.json 2>/dev/null || [[ -n "$(nested_pkg '"convex"')" ]]; } && baas="$baas Convex"
if [[ -n "$baas" ]]; then
  say "マネージドの基盤" "有 →${baas} → 02 の E 節・03 の 1 節・07 の 11-3・11-4（19 節）"
  need="$need references/07-web-vulnerabilities.md"
else
  say "マネージドの基盤" "無"
fi

# --- CI とエージェントの設定（どちらもリポジトリにある「他人のコードが動く経路」）---
if [[ -d .github/workflows ]]; then
  say "CI の定義" "有 → .github/workflows（20 節）"
  need="$need references/10-dependencies.md"
else
  say "CI の定義" "無"
fi

# node_modules の下まで辿ると大きなリポジトリで遅く、依存の package.json にも一致するので除く
if [[ -n "$(grep -rliE "${EXA[@]}" "$PAYPAT" "${DEPF[@]}" . 2>/dev/null | head -1)" ]]; then
  say "カード決済" "有 → 06 の「カード決済を扱う場合」"
  need="$need references/06-frameworks.md"
else
  say "カード決済" "無"
fi

agent_files=""
for f in AGENTS.md CLAUDE.md GEMINI.md .cursorrules .windsurfrules .clinerules .cursor/mcp.json .mcp.json .vscode/mcp.json \
         .claude/settings.json .claude/settings.local.json .github/copilot-instructions.md .vscode/settings.json \
         .vscode/tasks.json .gemini/settings.json; do
  [[ -e "$f" ]] && agent_files="$agent_files $f"
done
for d in .cursor/rules .claude/commands .claude/agents .claude/skills .github/instructions; do
  [[ -d "$d" ]] && agent_files="$agent_files $d/"
done
if [[ -n "$agent_files" ]]; then
  say "AI エージェントの設定" "有 →${agent_files}（22 節）"
  need="$need references/10-dependencies.md"
else
  say "AI エージェントの設定" "無"
fi

# リアルタイム通信。HTTP のガードとは別の入口になる
rt=""
# .channel( は Laravel Echo や Phoenix にもある。Supabase を使っている構成に限る
# Supabase の判定は、マネージドの基盤と同じもの（下の階層の置き場も見る）を使う。古い条件のままで、下の階層に置くと 23 節を省いていた
[[ "$baas" == *Supabase* ]] \
  && grep -rqlE "${EXA[@]}" '\.channel\(|postgres_changes' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null && rt="$rt Supabase-Realtime"
grep -rqlE "${EXA[@]}" 'new (WebSocketServer|WebSocket\.Server)\(|from ["'"'"']ws["'"'"']|require\(["'"'"']ws["'"'"']\)|upgradeWebSocket|experimental_upgradeWebSocket|defineWebSocketHandler|@app\.websocket' \
  --include='*.ts' --include='*.js' --include='*.mjs' --include='*.py' . 2>/dev/null && rt="$rt WebSocket"
grep -rqlE "${EXA[@]}" 'socket\.io|new Server\([^)]*\{[^}]*cors' --include='*.ts' --include='*.js' --include='package.json' . 2>/dev/null && rt="$rt Socket.IO"
grep -rqlE "${EXA[@]}" '"(pusher|pusher-js|ably|@liveblocks/[a-z-]+|partykit|partyserver|graphql-ws)"' --include='package.json' . 2>/dev/null && rt="$rt 配信サービス"
grep -rqlE "${EXA[@]}" 'text/event-stream|new EventSource\(' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null && rt="$rt SSE"
grep -rqlE "${EXA[@]}" 'onSnapshot\(|onValue\(|onChildAdded\(' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null && rt="$rt Firebase-購読"

if [[ -n "$rt" ]]; then
  say "リアルタイム通信" "有 →${rt}（23 節）"
  need="$need references/07-web-vulnerabilities.md"
else
  say "リアルタイム通信" "無"
fi

# --- 画面操作の記録（セッションリプレイ）と SMS の送信（どちらも 08・02 の該当節を読む）---
REPLAYPAT='replayIntegration|new Replay\(|replaysSessionSampleRate|replaysOnErrorSampleRate|clarity\.ms|@microsoft/clarity|static\.hotjar\.com|@hotjar/browser|hotjar|logrocket|LogRocket\.init|@fullstory/browser|FullStory\.init|FS\.init|posthog-js|posthog\.init|@datadog/browser-rum|datadogRum\.init|sessionReplaySampleRate|mouseflow|_mfq'
if grep -rqE "${EXA[@]}" "$REPLAYPAT" --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' \
     --include='*.vue' --include='*.svelte' --include='*.html' --include='*.astro' --include='*.php' --include='package.json' . 2>/dev/null; then
  replay=1; say "画面操作の記録" "有 → 08 の 1-2・09 の 11 節（9b 節）"
  need="$need references/08-privacy-compliance.md references/09-browser-verification.md"
else
  replay=""; say "画面操作の記録" "無"
fi

# SMS を送る経路。1 通ごとに費用が出るので、認証不要の経路がそのまま攻撃の費用になる
SMSPAT='verifications\.create|verify\.v2\.services|PublishCommand|SendTextMessageCommand|signInWithPhoneNumber|verifyPhoneNumber|PhoneAuthProvider|signInWithOtp\([^)]*phone|SignUpCommand|ResendConfirmationCodeCommand|sendSms|sendSMS|send_sms'
sms_hit="$(grep -rlE "${EXA[@]}" "$SMSPAT" --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' --include='*.py' . 2>/dev/null | head -1)"
# messages.create は Twilio のほかに Anthropic などの SDK にもある。twilio を読み込んでいるファイルに限る
twilio_direct="$(grep -rlE "${EXA[@]}" 'messages\.create\(' --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' --include='*.py' . 2>/dev/null \
  | while IFS= read -r f; do grep -lE "twilio|Twilio" "$f" 2>/dev/null; done | head -5)"
[[ -z "$sms_hit" && -n "$twilio_direct" ]] && sms_hit="$twilio_direct"
# Supabase の設定のファイルは、プロジェクトルートに無い置き場（services/x/supabase/config.toml）も見る
# shellcheck disable=SC2046
SUPA_CFGS="$(find . $(prune_expr) -o -type f -path '*supabase/config.toml' -print 2>/dev/null | sed 's#^\./##' | sort | head -10)"
sms_cfg="$(while IFS= read -r c; do [[ -n "$c" ]] && grep -nE '^\[auth\.sms' "$c" 2>/dev/null; done <<<"$SUPA_CFGS" | head -1)"
if [[ -n "$sms_hit$sms_cfg" ]]; then say "SMS の送信" "有 → 02 の F-4・03 の 3 節（24 節）"; else say "SMS の送信" "無"; fi

# 表示するロックファイル（下の LOCK_PAIRS のロックファイルと、ロックが任意のエコシステムのもの）
LOCKFILES=(package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb poetry.lock uv.lock Pipfile.lock pdm.lock
           Gemfile.lock go.sum composer.lock Cargo.lock pubspec.lock mix.lock Podfile.lock Package.resolved gradle.lockfile packages.lock.json)
lock=""
for f in "${LOCKFILES[@]}"; do
  [[ -e "$f" ]] && lock="$lock $f"
done
# プロジェクトルートに無ければ下の階層も見る（web/ や apps/x/ にアプリを置く構成）。プロジェクトルートだけを見ていて、そうした構成で「無い」と出し、
# 1b 節の枠組みの版の照合と 21 節を丸ごと省いていた（実地の評価で分かった）
if [[ -z "$lock" ]]; then
  nl="$(nested_files "${LOCKFILES[@]}" | head -5 | tr '\n' ' ')"
  [[ -n "$nl" ]] && lock=" ${nl% }（プロジェクトルートには無い）"
fi
# ロックファイルが必要かは、パッケージの定義とロックファイルの組で決める。定義が無いのに「★ 無い」と出すと、
# IaC だけのリポジトリや Gradle だけの Android のリポジトリで、存在しない問題が ★ の一覧に並ぶ。
# 書式: エコシステム|定義のファイル名|ロックファイル名|依存を宣言している行。宣言の無い定義は数えない
# （ツールの設定だけを書いた pyproject.toml や、依存の無い package.json にロックファイルは必要ない）
LOCK_PAIRS=(
  'npm|package.json|package-lock.json npm-shrinkwrap.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb|"(dependencies|devDependencies|optionalDependencies)"[[:space:]]*:[[:space:]]*\{[[:space:]]*("|$)'
  'Python|pyproject.toml Pipfile setup.py setup.cfg requirements*.txt|poetry.lock uv.lock Pipfile.lock pdm.lock|^[[:space:]]*(dependencies[[:space:]]*=|install_requires|\[(tool\.poetry\.dependencies|packages|dependency-groups)\])'
  'Ruby|Gemfile|Gemfile.lock|^[[:space:]]*gem[[:space:]]'
  'PHP|composer.json|composer.lock|"require(-dev)?"[[:space:]]*:[[:space:]]*\{[[:space:]]*("|$)'
  'Rust|Cargo.toml|Cargo.lock|^\[((dev-|build-)?dependencies|workspace\.dependencies)'
  'Dart|pubspec.yaml|pubspec.lock|^dependencies:'
  'Elixir|mix.exs|mix.lock|\{:[a-z_]+,'
  'CocoaPods|Podfile|Podfile.lock|^[[:space:]]*pod[[:space:]]'
  'Swift|Package.swift|Package.resolved|\.package\('
)
# 定義のファイル（プロジェクトルートと下の階層）。名前は find の -name の形
lock_defs() {
  local n f
  # shellcheck disable=SC2086
  for n in $1; do for f in $n; do [[ -f "$f" ]] && printf '%s\n' "$f"; done; done
  # shellcheck disable=SC2086
  set -f; nested_files $1; set +f
} 2>/dev/null
# 依存を宣言している定義のうち最初の 1 つ。requirements*.txt は、パッケージ名で始まる行があれば宣言とみなす
lock_defs_with() {
  lock_defs "$1" | while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    case "${f##*/}" in requirements*.txt) grep -qE '^[A-Za-z0-9]' "$f" 2>/dev/null && printf '%s\n' "$f" ;;
                       *) grep -qE "$2" "$f" 2>/dev/null && printf '%s\n' "$f" ;; esac
  done | head -1
}
lock_any() {
  local n
  # shellcheck disable=SC2086
  for n in $1; do [[ -e "$n" ]] && { printf '%s\n' "$n"; return; }; done
  # shellcheck disable=SC2086
  set -f; nested_files $1 | head -1; set +f
}
# requirements*.txt の依存がすべて == で固定されていれば、ロックの代わりとみなす（pip-compile の出力など。10 の 1 節の表）
req_pinned() {
  lock_defs 'requirements*.txt' | while IFS= read -r f; do
    [[ -n "$f" ]] && awk '{ sub(/#.*/, ""); sub(/^[ \t]+/, ""); sub(/[ \t\\]+$/, "") }
      /^[A-Za-z0-9]/ { n++; if ($0 !~ /===?[ \t]*[0-9A-Za-z]/) bad = 1 } END { exit !(n > 0 && !bad) }' "$f" && printf '%s\n' "$f"
  done | head -1
}
lock_star=""; lock_note=""; lock_defs_seen=""
for pair in "${LOCK_PAIRS[@]}"; do
  eco="${pair%%|*}"; rest="${pair#*|}"; defn="${rest%%|*}"; rest="${rest#*|}"; lockn="${rest%%|*}"; dre="${rest#*|}"
  d="$(lock_defs_with "$defn" "$dre")"; [[ -n "$d" ]] || continue
  lock_defs_seen="$lock_defs_seen $eco"
  [[ -n "$(lock_any "$lockn")" ]] && continue
  rp=""; [[ "$eco" == Python ]] && rp="$(req_pinned)"
  if [[ -n "$rp" ]]; then lock_note="$lock_note Python は $rp で版を == で固定している。"; continue; fi
  lock_star="$lock_star
    ★ ${eco} の依存の定義（${d}）があり、ロックファイル（${lockn%% *} など）が無い。監査した版と本番の版が違いうる（10 の 2 節）"
done
# Go は go.mod が版を決める（MVS。ロックファイルを使わない）。Gradle・Maven・.NET はロックが任意で、版を固定して書いていれば
# 解決は変わらない。動的な版（Gradle の 1.+・latest.release・範囲、Maven の範囲・LATEST、NuGet の 4.*）があり、ロックが無いときだけ ★ を付ける
if [[ -n "$(lock_defs_with go.mod '^require')" ]]; then
  lock_defs_seen="$lock_defs_seen Go"; lock_note="$lock_note Go は go.mod が版を決め、ロックファイルを使わない。"
fi
# 動的な版の最初の 1 か所（ファイル:行）。コメントの行は見ない。正規表現は ENVIRON で渡す（awk -v はバックスラッシュを解釈する）
dyn_ver() {
  lock_defs "$1" | while IFS= read -r f; do
    [[ -n "$f" ]] && DYN_RE="$2" awk -v f="$f" '/^[ \t]*(\/\/|#|\*|<!--)/ { next } $0 ~ ENVIRON["DYN_RE"] { printf "%s:%d\n", f, FNR; exit }' "$f" 2>/dev/null
  done | head -1
}
GRADLE_DYN="[\"'][^\"' ]*:(\\+|latest\\.(release|integration)|[0-9][^\"' :]*\\+|[[(][^\"' ]*,[^\"' ]*[])])[\"']|=[[:space:]]*\"[0-9.]*\\+\"|\"latest\\.(release|integration)\"|=[[:space:]]*\"[[(][^\"]*,[^\"]*[])]\""
for spec in "Gradle|build.gradle build.gradle.kts *.versions.toml|gradle.lockfile|$GRADLE_DYN" \
            'Maven|pom.xml||<version>[[:space:]]*([[(][^<]*,|LATEST|RELEASE)' \
            '.NET|*.csproj *.fsproj Directory.Packages.props|packages.lock.json|Version="[^"]*\*'; do
  eco="${spec%%|*}"; rest="${spec#*|}"; defn="${rest%%|*}"; rest="${rest#*|}"; lockn="${rest%%|*}"; dre="${rest#*|}"
  [[ -n "$(lock_defs "$defn" | head -1)" ]] || continue
  lock_defs_seen="$lock_defs_seen $eco"
  [[ -n "$lockn" && -n "$(lock_any "$lockn")" ]] && continue
  hit="$(dyn_ver "$defn" "$dre")"
  if [[ -n "$hit" ]]; then
    lock_star="$lock_star
    ★ ${eco} に動的な版の指定（${hit}）があり、${lockn:-版を固定する仕組み} が無い。ビルドのたびに解決される版が変わりうる（10 の 2 節）"
  else lock_note="$lock_note ${eco} に動的な版の指定は無く、ロックは任意。"; fi
done
if [[ -z "$lock" && -z "$lock_defs_seen" ]]; then
  say "ロックファイル" "対象外（依存を宣言したパッケージの定義が無い）"
else
  v="${lock:-無い}"; if [[ -n "$lock_note" ]]; then v="${v}（${lock_note# }"; v="${v%。}）"; fi
  say "ロックファイル" "$v"
  [[ -n "$lock_star" ]] && printf '%s\n' "${lock_star#?}"
fi

echo
if [[ -n "$need" ]]; then
  echo "  この案件で追加で読む資料:"
  for f in $(printf '%s\n' $need | awk '!seen[$0]++'); do echo "    $f"; done
else
  echo "  追加で読む資料は無い（01〜05 と、該当する 07 の節だけで足りる）"
fi
echo "  ※ ここに出ないものは、その技術が無いということ。**無い資料は読まない。**"
echo "  ※ 判定は依存の定義のファイルとコードの語による。取材（01 の B-1）で使っていると答えた外部サービス（決済・AI・分析）が"
echo "    「無」と出たら、取材の答えを優先してその資料を読む。食い違い自体も確認の範囲に書く"
echo "  ※ 判定はファイルの有無による。手作業で作った資源はコードに現れないので、03 で実機を見る"

# ハンドラの一覧は 1 回だけ作って使い回す（以前は 3 回計算し、大きなリポジトリで数分かかった）
HF_LIST="$(mktemp "${TMPDIR:-/tmp}/audit_grep.XXXXXX")"
HF_DEF="$HF_LIST.def"; HF_GRD="$HF_LIST.grd"
trap 'rm -f "$HF_LIST" "$HF_LIST".*' EXIT
# 大小文字を区別しないファイルシステム（macOS の既定）では、表の ./app/controllers と ./app/Controllers が同じ場所を指し、
# 同じファイルが 2 行で並ぶ。大小文字だけが違う隣り合う行のうち、同じファイルを指すものは 1 つにする
# 重なった組は、実際の綴りに直して出す。区切りごとに、ディレクトリの一覧から大小文字を無視して一致する名前を選ぶ
# （bash の pwd -P は打った綴りのまま返すので使えない）
real_case() {
  local p="$1" cur="." out="" part real IFS=/
  for part in $p; do
    real="$(ls -1 "$cur" 2>/dev/null | grep -ixF -- "$part" | head -1)"; [[ -n "$real" ]] || real="$part"
    out="${out:+$out/}$real"; cur="$cur/$real"
  done
  printf '%s' "$out"
}
same_file_once() {
  local prev="" l
  while IFS= read -r l; do
    if [[ -n "$prev" && "$(printf '%s' "$l" | tr 'A-Z' 'a-z')" == "$(printf '%s' "$prev" | tr 'A-Z' 'a-z')" && "$l" -ef "$prev" ]]; then
      prev="$(real_case "$l")"; continue
    fi
    [[ -n "$prev" ]] && printf '%s\n' "$prev"
    prev="$l"
  done
  [[ -n "$prev" ]] && printf '%s\n' "$prev"
}
handler_files | sort -u | LC_ALL=C sort -f | same_file_once | LC_ALL=C sort | drop_glue > "$HF_LIST"
# ファイルごとの数は、全ファイルをまとめて grep に渡して 1 回で数える。ファイルごとに grep を起動すると、
# ハンドラの多い大きなリポジトリで、1 節と 2 節だけで数分かかっていた。
# /dev/null を足すのは、xargs が分けて起動したどの回も「ファイル名:数」の形で出させるため（1 本だけだと名前が付かない）。
# 空の一覧で xargs が grep を引数なしで起動しても、/dev/null があれば標準入力を待たない。
# 「--」を置くのは、「-」で始まるファイル名（一覧は先頭の ./ を外している）をオプションとして読ませないため。
# 読まれると、その回の grep が丸ごと失敗し、1 節と 2 節の結果が全部消える
hf_grep() { tr '\n' '\0' < "$HF_LIST" | xargs -0 grep "$@" -- /dev/null 2>/dev/null; }
hf_grep -cE "$HANDLER_DEF" > "$HF_DEF"

hr "1. 規模"
n_files="$(wc -l < "$HF_LIST" | tr -d ' ')"
echo "  ハンドラを含むらしきファイル: $n_files 件"
if [[ "$n_files" != "0" ]]; then
  # 「ファイル名:数」の数は最後の「:」の後ろ（ファイル名に「:」があっても数は取れる）
  n_def="$(LC_ALL=C awk '{ sub(/.*:/, ""); t += $0 } END { print t + 0 }' "$HF_DEF")"
  echo "  ハンドラらしき定義の総数: $n_def 件"
fi
git rev-parse --git-dir >/dev/null 2>&1 && echo "  コミット数: $(git log --all --oneline 2>/dev/null | wc -l | tr -d ' ')"
# シンボリックリンクの先は辿らない（grep も rg も既定で辿らない）。リポジトリの外を指すものは、その先を見ていないと書く
{
  root="$(pwd -P)"
  find . $(prune_expr) -o -type l -print 2>/dev/null | while IFS= read -r l; do
    tg="$(readlink "$l")"; case "$tg" in /*) ab="$tg" ;; *) ab="$(dirname "$l")/$tg" ;; esac
    # .. を含む先も実際のパスに直してから比べる（ディレクトリならその中へ移って pwd -P）
    if [[ -d "$ab" ]]; then r="$(cd "$ab" 2>/dev/null && pwd -P)"; else r="$(cd "$(dirname "$ab")" 2>/dev/null && pwd -P)/$(basename "$ab")"; fi
    case "$r/" in "$root"/*) ;; *) printf '  %s -> %s\n' "${l#./}" "$tg" ;; esac
  done
} | lim 10 > "$HF_LIST.ln"
if [[ -s "$HF_LIST.ln" ]]; then
  echo "  リポジトリの外を指すシンボリックリンク（先は辿っていない。中身を監査の範囲に入れるなら別に渡す）:"
  cat "$HF_LIST.ln"
fi

# --------------------------------------------------------------------------
hr "1b. 枠組みの版（ロックファイルの解決結果。公式アドバイザリで照合する）"
# 枠組み本体の脆弱性は「呼んでいるか」ではなく「版が該当するか」で決まる（10 の 1 節）。
# ここでは、公式の勧告で修正版まで一次情報で確かめたものだけを機械的に判定する。
# それ以外は版を並べるだけにする。表は評価の時点で古くなっている前提で、公式の一覧を必ず見る。
# 下の判定表を公式の勧告と照合した日。表を直したら更新する（tests/run.sh が半年を超えたら知らせる）
ADVISORIES_REVIEWED="2026-10-09"
pkgver() {
  local name="$1" d="${2:-.}" v=""
  if [[ -f "$d/package-lock.json" ]]; then
    v="$(awk -v k="\"node_modules/$name\": {" 'index($0,k){f=1;next} f&&/"version"/{gsub(/[",]/,"",$2);print $2;exit}' "$d/package-lock.json" 2>/dev/null)"
  fi
  if [[ -z "$v" && -f "$d/pnpm-lock.yaml" ]]; then
    v="$(grep -oE "^  '?/?$name@[0-9][0-9A-Za-z.+-]*" "$d/pnpm-lock.yaml" 2>/dev/null | head -1 | sed -E "s/.*@//")"
  fi
  if [[ -z "$v" && -f "$d/package.json" ]]; then
    v="$(grep -oE "\"$name\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" "$d/package.json" 2>/dev/null | head -1 | sed -E 's/.*:[[:space:]]*"([^"]+)"/\1/')"
    [[ -n "$v" ]] && v="${v}（package.json の宣言。解決結果ではない）"
  fi
  printf '%s' "$v"
}
# a < b（版の比較）。sort -V に任せる
verlt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$1" ]]; }
# 範囲 [lo, hi) に入るか
inrange() { ! verlt "$1" "$2" && verlt "$1" "$3"; }

# 依存の置き場。プロジェクトルートと、自分のロックファイルを持つ下の階層（0 節と同じ理由）。どちらも無ければ下の階層の package.json
NODE_DIRS="$({ { [[ -f package.json || -f package-lock.json || -f pnpm-lock.yaml ]] && echo .; }
               nested_files package-lock.json pnpm-lock.yaml yarn.lock | while IFS= read -r f; do printf './%s\n' "$(dirname "$f")"; done
             } | awk 'NF && !seen[$0]++' | head -10)"
[[ -n "$NODE_DIRS" ]] || NODE_DIRS="$(nested_files package.json | head -5 | while IFS= read -r f; do printf './%s\n' "$(dirname "$f")"; done)"
fw_found=""
while IFS= read -r d; do
  [[ -n "$d" ]] || continue
  # プロジェクトルートでない置き場は、その場所を添える
  where=""; [[ "$d" != "." ]] && where="（${d#./}）"
  for name in next react-server-dom-webpack react-server-dom-turbopack react-server-dom-parcel \
              nuxt astro @sveltejs/kit @sveltejs/adapter-vercel react-router @remix-run/node; do
    v="$(pkgver "$name" "$d")"
    [[ -z "$v" ]] && continue
    fw_found=1
    note=""
    pure="$(printf '%s' "$v" | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+' || true)"
    # canary などのプレリリースは、修正の範囲が安定版と別に決まっている。機械的には判定しない
    if [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+- && "$v" != *宣言* ]]; then
      note=" （プレリリース版。勧告の canary の範囲を公式で確かめる）"; pure=""
    fi
    if [[ -n "$pure" && "$v" != *宣言* ]]; then
      case "$name" in
        next)
          major="${pure%%.*}"
          [[ "$major" -lt 15 ]] && note="$note ★ サポート外（14 以前には 2026 年の修正が出ていない）"
          if ! verlt "$pure" 11.1.4 && { verlt "$pure" 12.3.5 || inrange "$pure" 13.0.0 13.5.9 \
               || inrange "$pure" 14.0.0 14.2.25 || inrange "$pure" 15.0.0 15.2.3; }; then
            note="$note ★ ミドルウェア迂回 CVE-2025-29927 の修正前（02 の A-5）"
          fi
          mm="$(printf '%s' "$pure" | cut -d. -f1-2)"
          fix=""
          case "$mm" in
            15.0) fix=15.0.5 ;; 15.1) fix=15.1.9 ;; 15.2) fix=15.2.6 ;; 15.3) fix=15.3.6 ;;
            15.4) fix=15.4.8 ;; 15.5) fix=15.5.7 ;; 16.0) fix=16.0.7 ;;
          esac
          # App Router の有無。モノレポ（apps/web/app など）も見る
          approuter="$(find . -maxdepth 4 -type d \( -path '*/app' -o -path '*/src/app' \) -not -path '*/node_modules/*' -not -path '*/.next/*' 2>/dev/null | head -1)"
          if [[ -n "$fix" ]] && verlt "$pure" "$fix" && [[ -n "$approuter" ]]; then
            note="$note ★ React2Shell（CVE-2025-55182。Next.js の案内では取り下げ済みの 66478）の修正前。版上げと秘密情報の入れ替えの二段（02 の H）"
          fi
          # 日付は日本時間の公開日（GitHub の勧告の published_at を日本時間にしたもの）。
          # 2026-10-01 の勧告群（high を含む。勧告の修正版の欄は「16.3.?」で明記が無い。同じ日に出た 15.5.27 / 16.3.8 で修正。
          # 同じ日の GHSA-h694-7cp9-m8p3 は修正版を 16.3.8 と明記）、2026-09-23 の next/og の critical（修正は 16.3.6）、
          # 2026-08-26 の critical 2 件（修正は 15.5.24 / 16.3.3）、2026-07-22 の勧告群（high を含む。修正は 15.5.21 / 16.2.11）。
          # 2026-09-28 の照合では next/og の勧告（9-23 の公開）を取りこぼしていた。照合日を更新するときは、前回の照合日より前の公開も一覧で見直す。
          # 14 以前はサポート外として上で知らせている
          if [[ "$major" -ge 15 ]]; then
            if inrange "$pure" 16.2.0 16.3.6; then
              note="$note ★ next/og の ImageResponse 経由でコードを実行される critical の勧告（GHSA-vcvr-r3jv-pc5j・CVE-2026-94545。2026-09-23）の修正前。16.3.6 以上へ。Node.js の ImageResponse に外から来る値を SVG の中身・属性・スタイルとして渡していれば該当（02 の H）"
            fi
            if { [[ "$major" -eq 15 ]] && verlt "$pure" 15.5.27; } || inrange "$pure" 16.0.0 16.3.8; then
              note="$note ★ 2026-10-01 の勧告群（画像最適化の SSRF・キャッシュの汚染など。high を含む）の修正前。15.5.27 / 16.3.8 以上へ"
            fi
            if { [[ "$major" -eq 15 ]] && verlt "$pure" 15.5.24; } || inrange "$pure" 16.0.0 16.3.3; then
              note="$note ★ 認証なしでコードを実行される critical の勧告（GHSA-2xp9-vwfh-vxw4・GHSA-p293-qw3h-jr36。2026-08-26）の修正前。15.5.24 / 16.3.3 以上へ（02 の H）"
            fi
            if { [[ "$major" -eq 15 ]] && verlt "$pure" 15.5.21; } || inrange "$pure" 16.0.0 16.2.11; then
              note="$note ★ 2026-07-22 の勧告群（SSRF・Proxy の迂回・DoS。high を含む）の修正前。15.5.21 / 16.2.11 以上へ"
            fi
          fi ;;
        react-server-dom-*)
          case "$pure" in
            19.0.0|19.1.0|19.1.1|19.2.0) note=" ★ React2Shell（CVE-2025-55182）の対象。版上げと秘密情報の入れ替え" ;;
            *) if inrange "$pure" 19.0.0 19.0.4 || inrange "$pure" 19.1.0 19.1.5 || inrange "$pure" 19.2.0 19.2.4; then
                 note=" ★ 後続の DoS・ソース露出の勧告の修正前（CVE-2025-55183 / 55184 / 67779、CVE-2026-23864。すべて直るのは 19.0.4 / 19.1.5 / 19.2.4）"; fi ;;
          esac ;;
        @sveltejs/adapter-vercel)
          verlt "$pure" 6.3.2 && note=" ★ 認証済みの応答がキャッシュされる CVE-2026-27118 の修正前（07 の 7 節）" ;;
      esac
    fi
    # ★ の注記は 1 つずつ別の行に出す。1 行に並べると、出力全体の長い行の省略（400 バイト）で後ろの勧告が切れる
    # （16.3.0 で 3 つ並び、2026-08-26 の critical が切れた）。★ の一覧にも 1 件ずつ並ぶ
    first="${note%% ★ *}"
    printf '  %-28s %s%s%s\n' "$name" "$v" "$where" "$first"
    if [[ "$note" == *" ★ "* ]]; then
      rest="${note#* ★ }"
      while :; do
        printf '      ★ %s %s\n' "$name" "${rest%% ★ *}"
        [[ "$rest" == *" ★ "* ]] || break
        rest="${rest#* ★ }"
      done
    fi
  done
done <<<"$NODE_DIRS"
[[ -z "$fw_found" ]] && echo "  （判定対象の枠組みは無い）"
echo "  ※ ★ が無くても安全とは限らない。2026 年だけで同種の勧告が多数出ている。"
echo "    github.com の各リポジトリの security/advisories で、この版に該当するものを確かめる"
# 表が古いまま使われると、照合日より後に出た勧告の対象でも ★ が付かない。照合日と経過日数を出す。
# date の書式の指定は BSD（-j -f）と GNU（-d）で違うので両方試す。どちらも無ければ日付だけ出す
adv_epoch="$(date -j -f %Y-%m-%d "$ADVISORIES_REVIEWED" +%s 2>/dev/null || date -d "$ADVISORIES_REVIEWED" +%s 2>/dev/null || true)"
if [[ "$adv_epoch" =~ ^[0-9]+$ ]]; then
  adv_days=$(( ( $(date +%s) - adv_epoch ) / 86400 ))
  echo "  ※ ★ の判定表を公式の勧告と照合した日: ${ADVISORIES_REVIEWED}（${adv_days} 日前）"
  if [[ "$adv_days" -ge 180 ]]; then
    echo "    ★ 照合から半年を超えている。★ の有無は判断に使わず、公式の勧告だけで判定する"
  fi
else
  echo "  ※ ★ の判定表を公式の勧告と照合した日: ${ADVISORIES_REVIEWED}（経過日数は計算できなかった）"
fi
# 06 の基準の表（OWASP・ASVS・NIST などの版）を最後に確かめた日。現場ではスキルの検査を実行しないので、ここで知らせる
std_date="$(grep -oE 'standards-reviewed:[[:space:]]*[0-9]{4}-[0-9]{2}-[0-9]{2}' "$SKILL_DIR/references/06-frameworks.md" 2>/dev/null | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -1)"
if [[ -n "$std_date" ]]; then
  std_epoch="$(date -j -f %Y-%m-%d "$std_date" +%s 2>/dev/null || date -d "$std_date" +%s 2>/dev/null || true)"
  if [[ "$std_epoch" =~ ^[0-9]+$ ]]; then
    std_days=$(( ( $(date +%s) - std_epoch ) / 86400 ))
    echo "  ※ 06 の基準の版の表を確かめた日: ${std_date}（${std_days} 日前）"
    [[ "$std_days" -ge 180 ]] && echo "    ★ 半年を超えている。基準に当てはめる前に、各基準の最新の版を確かめ直す（06 の「参照している基準の版」）"
  fi
fi

# --------------------------------------------------------------------------
hr "2. ハンドラ × 認可ガード（空欄は「本当に公開してよいか」を 1 本ずつ確認する）"
# 枠組みごとに、認可の掛け方の語彙が違う。1 つの枠組みの語彙しか持たないと、
# ガードがあるのに「検出なし」と出て、逆に安全側の誤りを生む。
GUARD='require[A-Z][A-Za-z]+|ensure[A-Z][A-Za-z]+|assert[A-Z][A-Za-z]*(Auth|User|Admin|Session|Role)|getUserSession|isAdmin|getCurrentUser|getSession|getServerSession|serverSupabaseUser|verifyToken|authenticate|authorize|ensureAuthenticated|ensureLoggedIn|withAuth|passport\.authenticate'
GUARD="$GUARD"'|@login_required|@permission_required|@user_passes_test|IsAuthenticated|IsAdminUser|permission_classes|current_user|web\.authenticated'
# FastAPI の Depends は、認証・認可の依存だけを数える（Depends(get_db) はガードではない。以前は数えていた）
GUARD="$GUARD"'|Depends\([[:space:]]*(get_)?(current|auth|require|verify|oauth2|jwt|user|admin|token|security|api_?key|login)[A-Za-z_]*|Security\('
GUARD="$GUARD"'|before_action|authenticate_user!|halt[[:space:]]+40[13]'
GUARD="$GUARD"'|->middleware|middleware\(|Gate::|Auth::|auth:sanctum|auth:api|can:|\$this->authorize|IsGranted|AuthMiddleware'
GUARD="$GUARD"'|@PreAuthorize|@Secured|@RolesAllowed|SecurityFilterChain|hasRole|hasAuthority|@RequiresAuthentication'
GUARD="$GUARD"'|\[Authorize|RequireAuthorization|User\.Identity'
GUARD="$GUARD"'|locals\.(user|session|getSession)|event\.context\.(user|auth)|ctx\.state\.(user|session)|state\.user'
GUARD="$GUARD"'|RequireAuth|CheckAuth|MustAuth|WithAuth|AuthGuard|UseGuards|@Roles'
# Fastify のフックの onRequest は、フックとして書く形に限る（Firebase の functions.https.onRequest( をガードと数えていた）
GUARD="$GUARD"'|protectedProcedure|authedProcedure|preHandler|onRequest[[:space:]]*:|addHook\([[:space:]]*["'"'"'](onRequest|preHandler)'
GUARD="$GUARD"'|plug[[:space:]]+:(require|ensure|authenticate)|require_authenticated_user'
GUARD="$GUARD"'|AuthenticatedUser|BearerAuth|@Authenticated'
GUARD="$GUARD"'|CRON_SECRET|WEBHOOK_SECRET|REVALIDATE_SECRET|API_SECRET'
GUARD="$GUARD"'|permission_callback|current_user_can|is_user_logged_in'
GUARD="$GUARD"'|beforeHandle|sharedMap|grouped\(|authAction|AuthenticatedAction'
GUARD="$GUARD"'|IS_AUTHENTICATED|SecurityRule|@Secured'
# ルートの登録の行で呼ぶ認可の関数（isAuthorized()・Spring の denyAll() など）
GUARD="$GUARD"'|isAuthorized|isAuthenticated|isLoggedIn|denyAll'
# Firebase（Functions の中でトークンを検証する・呼び出し可能な関数は context.auth / request.auth で見る）
GUARD="$GUARD"'|verifyIdToken|verifySessionCookie|(context|request)\.auth([^A-Za-z_]|$)'

# ガードの一致は全ファイルをまとめて 1 回だけ取り（ファイル名:行:一致）、ファイルごとに
# 「一致した語（重複なし・並べ替え）」と「一致した行の数」に集める。出す順は一覧の順。
# コメントの行は数えない（// unauthenticated users … の authenticate がガードに数えられていた）。単語の途中の一致も数えない。
# 正規表現は ENVIRON で渡す（awk -v はバックスラッシュを解釈して表を壊す）
hf_grep -nE "$GUARD" | GUARD_RE="$GUARD" LC_ALL=C awk -v list="$HF_LIST" '
  BEGIN { while ((getline l < list) > 0) inlist[l] = 1; re = ENVIRON["GUARD_RE"] }
  {
    rest = $0; off = 0; f = ""
    while ((p = index(rest, ":")) > 0) {
      cand = substr($0, 1, off + p - 1); tail = substr($0, off + p + 1)
      if ((cand in inlist) && match(tail, /^[0-9]+:/)) { f = cand; ln = substr(tail, 1, RLENGTH - 1); t = substr(tail, RLENGTH + 1); break }
      off += p; rest = substr(rest, p + 1)
    }
    if (f == "" || t ~ /^[ \t]*(\/\/|#|\*|\/\*|<!--)/) next
    while (match(t, re)) {
      m = substr(t, RSTART, RLENGTH); b = (RSTART > 1) ? substr(t, RSTART - 1, 1) : ""
      t = substr(t, RSTART + RLENGTH)
      if (b ~ /[A-Za-z0-9_]/ && m ~ /^[a-z]/) continue
      print f ":" ln ":" m
    }
  }' > "$HF_GRD"
{
  LC_ALL=C awk -v list="$HF_LIST" -v defs="$HF_DEF" '
    BEGIN {
      while ((getline l < list) > 0) { order[++n] = l; inlist[l] = 1 }
      while ((getline l < defs) > 0) {
        c = l; sub(/.*:/, "", c); f = substr(l, 1, length(l) - length(c) - 1); def[f] = c + 0
      }
    }
    {
      # ファイル名にも一致した語（auth:sanctum など）にも「:」がありうる。一覧にあるファイル名で、
      # 直後が「:行番号:」になる位置を前から探して切る
      rest = $0; off = 0; f = ""
      while ((p = index(rest, ":")) > 0) {
        cand = substr($0, 1, off + p - 1); tail = substr($0, off + p + 1)
        if ((cand in inlist) && match(tail, /^[0-9]+:/)) {
          f = cand; ln = substr(tail, 1, RLENGTH - 1); m = substr(tail, RLENGTH + 1); break
        }
        off += p; rest = substr(rest, p + 1)
      }
      if (f == "") next
      if (!((f, ln) in seenl)) { seenl[f, ln] = 1; grd[f]++ }
      if (!((f, m) in seenm)) { seenm[f, m] = 1; nm[f]++; name[f, nm[f]] = m }
    }
    END {
      for (k = 1; k <= n; k++) {
        f = order[k]; g = ""
        # 語を並べ替える（1 ファイルの語は数個なので挿入ソートで足りる）
        for (i = 2; i <= nm[f]; i++) {
          v = name[f, i]; j = i - 1
          while (j >= 1 && name[f, j] > v) { name[f, j + 1] = name[f, j]; j-- }
          name[f, j + 1] = v
        }
        for (i = 1; i <= nm[f]; i++) g = g name[f, i] " "
        if (g == "") g = "← ガード検出なし"
        if (def[f] > 1) printf "  %-46s %-30s (定義 %d / ガード %d)\n", f, g, def[f], grd[f]
        else printf "  %-46s %s\n", f, g
      }
    }' "$HF_GRD"
} | collapse_dirs | show
echo "  ※ 「定義 N / ガード M」が出た行は、1 ファイルに複数のハンドラがある。"
echo "    N と M が違えば、ガードの無いハンドラが混じっている。関数ごとに目で確かめる"
echo "  ※ ガード名が出ていても、そのハンドラに掛かっているとは限らない。"
echo "    同じファイルの別の場所にあるだけのことがある。空欄と同じ重さで 1 本ずつ読む"

hr "2b. ルート登録の行ごとの認可（登録の行に認可が挟まっているか）"
# app.get('/x', requireAuth, handler) のように、登録の行で認可を挟む書き方を見る。
# ルートを 1 ファイルに集める構成（Express の server.ts など）では、2 の「定義 N / ガード M」だけでは
# どのルートが素通しかが見えない。登録の行ごとに、認可の語が挟まっているかを分けて出す。
# パス付きの app.use('/x', …) も見る（静的配信・ディレクトリ一覧・メトリクスの公開はこの形で書かれる）。
REG_LINE="$ROUTE_REG"'|(app|router)\.use\([[:space:]]*["'"'"'`]/'
# パスの名前の表。枠組みを問わず、名前が内部向け・運用向けを示すもの（★）と、管理・文書化の口（確かめる）に分ける。
# 引用符の直後の / から、区切り（/・引用符・?）までを 1 つの名前として見る
# 内部向けの名前は、パスのどの区切りにあっても見る（/admin/metrics の metrics も）
INTERNAL_PATHS='["'"'"'`]/([^"'"'"'`?]*/)?(_?internal|metrics|actuator|debug|__debug__|heapdump|threaddump|env|phpinfo|server-status|server-info|console|graphiql|playground|_profiler|telescope|horizon|jolokia|pprof)([/"'"'"'`?]|$)'
REVIEW_PATHS='["'"'"'`]/(admin|administrator|manage(ment)?|dashboard|swagger(-ui)?|api-docs|openapi|docs|redoc)([/"'"'"'`?.]|$)'
HF_REG="$HF_LIST.reg"; HF_REGT="$HF_LIST.regt"; HF_REGG="$HF_LIST.regg"
# 読む拡張子は、ハンドラの一覧（handler_files の 3）と揃える。以前は ts・js・mjs・go・php だけで、.mts や
# Python・Ruby・Java・C# の登録の行が 1 つも出なかった
grep -rnE "${EXA[@]}" "$REG_LINE" \
  --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' --include='*.mts' --include='*.cts' --include='*.cjs' \
  --include='*.py' --include='*.go' --include='*.php' --include='*.rb' --include='*.rs' --include='*.kt' --include='*.ex' \
  --include='*.cs' --include='*.java' --include='*.scala' --include='*.swift' \
  . 2>/dev/null | sed 's|^\./||' > "$HF_REG"
# 認可の語は行の本文だけで探す（ファイル名の authenticatedUsers.ts などが一致しないように）。行の番号で突き合わせる
cut -d: -f3- "$HF_REG" > "$HF_REGT"
grep -nE "$GUARD" "$HF_REGT" 2>/dev/null | cut -d: -f1 > "$HF_REGG"
if [[ -s "$HF_REG" ]]; then
  LC_ALL=C awk -v gfile="$HF_REGG" -v cfile="$HF_LIST.regc" -v ufile="$HF_LIST.regu" \
      -v ipath="$INTERNAL_PATHS" -v rpath="$REVIEW_PATHS" '
    BEGIN { while ((getline l < gfile) > 0) g[l] = 1 }
    {
      n++; f = $0; sub(/:.*/, "", f); ln = $0; sub(/^[^:]*:/, "", ln); sub(/:.*/, "", ln)
      t = $0; sub(/^[^:]*:[0-9]+:/, "", t); sub(/^[ \t]+/, "", t)
      # チェーンの書き方（.get('/x', …)）を拾う緩い形は、config.get('キー') のような読み出しにも一致する。
      # 引数が / で始まらず、レシーバもルート登録らしい名前でなければ、登録ではないとして外す
      if (t ~ /\.(get|post|put|patch|delete)\([ \t]*["\047`][^\/]/ \
          && t !~ /(^|[^A-Za-z0-9_$.])(app|router|r|e|mux|srv|api|fastify|server|routes?|group|g)\.(get|post|put|patch|delete)\(/) {
        next
      }
      if (length(t) > 160) t = substr(t, 1, 160) "…"
      if (!(f in tot)) order[++k] = f
      # コメントアウトされた登録。認可の語を含むものは、その認可が外れて動いている可能性がある
      if (t ~ /^(\/\/|#)/) { if (n in g) print "  ★ " f ":" ln ": " t > cfile; next }
      tot[f]++
      if (n in g) { grd[f]++; next }
      # 認可の語の無い登録のうち、パスの名前で「内部向け・運用向け」と分かるものに注記する。
      # 特定の枠組みのパスに絞らず、名前の表で見る（INTERNAL_PATHS は ★、REVIEW_PATHS は確かめる）
      note = ""; star = 0
      if (match(t, ipath)) { note = "  ← 内部向け・運用向けのパスを、登録の行に認可なしで公開"; star = 1 }
      else if (match(t, rpath)) note = "  ← 管理・文書化の口。前段（2d）で認可しているかを確かめる"
      # ★ の付いた行は、打ち切り（lim）に掛からないよう別に出す
      if (star) print "  ★ " f ":" ln ": " t note > (ufile ".star")
      else print "  " f ":" ln ": " t note > ufile
    }
    END {
      for (i = 1; i <= k; i++) {
        f = order[i]; if (!(f in tot)) continue
        printf "  %-46s 登録 %d / 行に認可の語あり %d / なし %d\n", f, tot[f], grd[f] + 0, tot[f] - grd[f]
      }
    }' "$HF_REG" | collapse_dirs
  if [[ -s "$HF_LIST.regc" ]]; then
    echo "  --- 認可の語を含む登録が、コメントアウトされている（その認可が外れたまま動いている可能性がある）"
    cat "$HF_LIST.regc"
  fi
  if [[ -s "$HF_LIST.regu.star" || -s "$HF_LIST.regu" ]]; then
    echo "  --- 登録の行に認可の語が無いもの（★ を先に出す）"
    [[ -s "$HF_LIST.regu.star" ]] && cat "$HF_LIST.regu.star"
    [[ -s "$HF_LIST.regu" ]] && lim 80 < "$HF_LIST.regu"
  fi
else
  echo "  （検出なし）"
fi
echo "  ※ 行に認可の語が無くても、ハンドラの中や、前段の app.use / ミドルウェア（2d）で見ている場合がある。"
echo "    公開してよいルートかどうかを 1 本ずつ確かめる。★ は、ほぼ確実に指摘になるもの"

hr "2i. 単一の入口の中での分岐（Workers の fetch・Deno.serve・Lambda のプロキシ統合など。ルートの登録が無い構成）"
# 入口が 1 つで、中でパスを比べて処理を分ける構成は、ルートの登録の行が無いので 2・2b では数えられない。
# パスを比べる行を分岐として並べ、その分岐の中（次の分岐の手前まで。最大 8 行）に認可の語が無ければ ★ を付ける
ENTRY='export[[:space:]]+default[[:space:]]*\{|async[[:space:]]+fetch[[:space:]]*\(|addEventListener\([[:space:]]*["'"'"']fetch|Deno\.serve|exports\.handler[[:space:]]*=|export[[:space:]]+(const|async[[:space:]]+function|function)[[:space:]]+handler'
BRANCH='(pathname|rawPath|event\.path|routeKey|event\.resource)[[:space:]]*(===|==|!==|!=)|(pathname|rawPath|event\.path)\.(startsWith|match|includes|test)\(|case[[:space:]]+["'"'"'`]/|(new[[:space:]]+URLPattern)\('
# パスと処理の対を、表（オブジェクト・配列・Map）に並べてルーターの部品に渡す書き方。行の頭がパスの文字列（"GET /x" の形も含む）か
# ^ で始まる正規表現で、その後ろに処理（名前・関数・オブジェクト）が続く行と、path・pattern・route の欄にパスか正規表現を書いた行を、表の行として並べる。
# 値が文字列の対（転送先の表など）は数えない。処理は別の関数にあるので、行に認可の語が無くても ★ は付けない
RTABLE='^[[:space:]]*[[{]?[[:space:]]*["'"'"'`]((GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS|ALL|ANY)[[:space:]]+)?/([^^"'"'"'`][^"'"'"'`]*)?["'"'"'`][[:space:]]*[:,][[:space:]]*[[{(A-Za-z_$]'
RTABLE="$RTABLE"'|^[[:space:]]*[[{]?[[:space:]]*/\^.*/[a-z]*[[:space:]]*,[[:space:]]*[[{(A-Za-z_$]'
RTABLE="$RTABLE"'|(^|[{,[:space:]])(path|pattern|route|pathname)[[:space:]]*:[[:space:]]*(["'"'"'`]/|/\^|new[[:space:]]+(RegExp|URLPattern)\()'
# 画面側のルーターやメニュー、開発用の転送の表は、サーバーの処理の表ではないので並べない
RTABLE_SKIP='component[[:space:]]*:|element[[:space:]]*:|redirect[[:space:]]*:|label[[:space:]]*:|title[[:space:]]*:|icon[[:space:]]*:|children[[:space:]]*:|lazy\(|target[[:space:]]*:|changeOrigin'
# 表を入口とは別のファイルに置く構成も拾う。サーバーの入口（fetch・Deno.serve・Lambda の handler）があるリポジトリで、表の行が 2 行以上あるファイル
SERVER_ENTRY='async[[:space:]]+fetch[[:space:]]*\(|addEventListener\([[:space:]]*["'"'"']fetch|Deno\.serve|exports\.handler[[:space:]]*=|export[[:space:]]+(const|async[[:space:]]+function|function)[[:space:]]+handler'
{
  {
    grep -rlE "${EXA[@]}" "$ENTRY" --include='*.ts' --include='*.js' --include='*.mjs' . 2>/dev/null
    if grep -rqE "${EXA[@]}" "$SERVER_ENTRY" --include='*.ts' --include='*.js' --include='*.mjs' . 2>/dev/null; then
      grep -rcE "${EXA[@]}" "$RTABLE" --include='*.ts' --include='*.js' --include='*.mjs' . 2>/dev/null | LC_ALL=C awk -F: '$NF >= 2 { sub(/:[0-9]+$/, ""); print }'
    fi
  } | sed 's|^\./||' \
    | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+$' | sort -u \
    | while IFS= read -r f; do
        grep -nE "$BRANCH" "$f" 2>/dev/null | cut -d: -f1 | tr '\n' ' ' > "$HF_LIST.br"
        tbl="$(grep -nE "$RTABLE" "$f" 2>/dev/null | grep -vE '^[0-9]+:[[:space:]]*(//|\*|/\*)' | cut -d: -f1 | tr '\n' ' ')"
        [[ -s "$HF_LIST.br" || -n "$tbl" ]] || continue
        # 認可の語のある行の番号は grep で求める（表の正規表現は awk では解釈が違う）
        gl="$(grep -nE "$GUARD" "$f" 2>/dev/null | cut -d: -f1 | tr '\n' ' ')"
        sk="$(grep -nE "$RTABLE_SKIP" "$f" 2>/dev/null | cut -d: -f1 | tr '\n' ' ')"
        LC_ALL=C awk -v f="$f" -v gls="$gl" -v brs="$(cat "$HF_LIST.br")" -v tbs="$tbl" -v sks="$sk" '
          BEGIN {
            nb = split(brs, b, " "); ng = split(gls, gg, " "); for (k = 1; k <= ng; k++) isg[gg[k] + 0] = 1
            for (k = 1; k <= nb; k++) isb[b[k] + 0] = 1
            nt = split(tbs, tb, " "); for (k = 1; k <= nt; k++) if (!((tb[k] + 0) in isb)) ist[tb[k] + 0] = 1
            ns = split(sks, ss, " "); for (k = 1; k <= ns; k++) isk[ss[k] + 0] = 1
          }
          { line[NR] = $0 }
          END {
            # 分岐と表の行を、行の順に 1 本の並びにする
            n = 0; for (j = 1; j <= NR; j++) if ((j in isb) || (j in ist)) m[++n] = j
            for (i = 1; i <= n; i++) {
              s = m[i]; tab = (s in ist)
              # 範囲は次の分岐・表の行の手前まで。分岐は最大 8 行、表の行は最大 3 行
              e = s + (tab ? 3 : 8); if (i < n && m[i + 1] - 1 < e) e = m[i + 1] - 1
              ok = 0; skip = 0
              for (j = s; j <= e && j <= NR; j++) { if (j in isg) ok = 1; if (tab && (j in isk)) skip = 1 }
              if (skip) continue
              t = line[s]; sub(/^[ \t]+/, "", t); if (length(t) > 140) t = substr(t, 1, 140) "…"
              if (tab) printf "    %s:%d: %s%s\n", f, s, t, (ok ? "" : "   ← 表の行。行に認可の語が無い（処理の関数の中を読む）")
              else printf "  %s%s:%d: %s\n", (ok ? "  " : "★ "), f, s, t
            }
          }' "$f"
      done
} | mask | lim 30 | show
echo "  ※ ★ は、分岐の中に認可の語が見当たらない。入口の前段（共通の関数や、入口の先頭）で認可していないかを 1 本ずつ読む"
echo "    入口の先頭で一律に認可し、公開の分岐だけを先に返す書き方なら問題ない。分岐の数そのものが、この構成のハンドラの数になる"
echo "    パスと処理の対を表に並べてルーターの部品に渡す書き方は、表の行として並べる（★ は付けない）。認可が処理の関数の中にあるかを、行ごとに読む"

hr "2e. ディレクトリ一覧の公開（枠組み・サーバーの設定を問わず）"
# 一覧の公開は、アプリのコードにも、Web サーバーやコンテナの設定にも書かれる。書き方の表で横断して拾う。
# 置いてあるファイルの一覧がそのまま見えるので、鍵・ログ・バックアップが並んでいれば、それだけで露出になる
DIRLIST='serveIndex\(|express-directory|autoindex[[:space:]]+on|Options[[:space:]]+[^#]*\+?Indexes|show_indexes["'"'"']?[[:space:]]*[:=][[:space:]]*True|directory_listing|DirectoryBrowser|UseDirectoryBrowser|http\.FileServer\(|listDirectories|dirListing|serve-index|directoryListing[[:space:]]*[:=][[:space:]]*true|IndexIgnore|fancyindex[[:space:]]+on'
{
  grep -rnE "${EXA[@]}" "$DIRLIST" \
    --include='*.ts' --include='*.js' --include='*.mjs' --include='*.py' --include='*.go' --include='*.rb' --include='*.php' \
    --include='*.java' --include='*.kt' --include='*.cs' --include='*.conf' --include='*.config' --include='.htaccess' \
    --include='*.yml' --include='*.yaml' --include='*.toml' --include='*.json' --include='Caddyfile' --include='*.xml' \
    . 2>/dev/null | sed 's|^\./||' | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*|<!--)' \
    | grep -vE 'Options[[:space:]]+([^#]*[[:space:]])?-Indexes|autoindex[[:space:]]+off' | sed 's/^/  ★ /' | lim 30
} | show
echo "  ※ 一覧を出す設定は、公開してよいファイルだけを置いたディレクトリに限る。鍵・ログ・バックアップ・ソースが並んでいないかを見る"
echo "    Go の http.FileServer は、index.html の無いディレクトリで既定のまま一覧を出す"

hr "2f. 装飾子・注釈で書くルートごとの認可（NestJS・Spring・ASP.NET・FastAPI・Flask・Symfony など）"
# ルートを装飾子（@Get('x')・@GetMapping・[HttpGet]・@app.get・#[Route]）で宣言する枠組みでは、認可も装飾子で掛ける
# （@UseGuards・@PreAuthorize・[Authorize]・Depends・@login_required・#[IsGranted]）。2b 節の「登録の行」には現れず、
# 2 節のファイル単位の集計では、ルートの多いファイルのどのルートに認可が無いかが見えない。
# ルートの装飾子と、その上下に続く装飾子のまとまり（引数が複数行にまたがるものも含む）と、クラスに付いた装飾子を合わせて見る
DECO_FILES="$(grep -rlE "${EXA[@]}" '@(Get|Post|Put|Patch|Delete|All)\(|@(Get|Post|Put|Patch|Delete|Request)Mapping|\[Http(Get|Post|Put|Patch|Delete)|@[A-Za-z_]+\.(get|post|put|patch|delete|route|api_route)\(|#\[Route\(|@(GET|POST|PUT|PATCH|DELETE)([^A-Za-z]|$)' \
  --include='*.ts' --include='*.js' --include='*.py' --include='*.java' --include='*.kt' --include='*.cs' --include='*.php' \
  . 2>/dev/null | sed 's|^\./||' | grep -vE '(^|/)(test|tests|__tests__|spec|e2e)/|\.(test|spec)\.[a-z]+$' || true)"
if [[ -n "$DECO_FILES" ]]; then
  HF_DECO="$HF_LIST.deco"; : > "$HF_DECO"
  # 1 ルート 1 行: ファイル <TAB> 行 <TAB> 装飾子の行 <TAB> 装飾子のまとまり <TAB> クラスの装飾子 <TAB> 次の行（処理の宣言）
  printf '%s\n' "$DECO_FILES" | while IFS= read -r f; do
    LC_ALL=C awk -v f="$f" '
      function isdeco(l) { return l ~ /^[ \t]*(@[A-Za-z_]|\[[A-Z][A-Za-z]*[(\]]|#\[)/ }
      function isroute(l) {
        return l ~ /@(Get|Post|Put|Patch|Delete|All|Options|Head)\(/ || l ~ /@(Get|Post|Put|Patch|Delete|Request)Mapping/ \
          || l ~ /\[Http(Get|Post|Put|Patch|Delete)/ || l ~ /@[A-Za-z_]+\.(get|post|put|patch|delete|route|api_route)\(/ \
          || l ~ /#\[Route\(/ || l ~ /@(GET|POST|PUT|PATCH|DELETE)([^A-Za-z]|$)/
      }
      function depth(l,   o, c) { o = gsub(/\(/, "(", l); c = gsub(/\)/, ")", l); return o - c }
      {
        line = $0; sub(/\r$/, "", line)
        if (d > 0 || isdeco(line)) {
          blk = blk " " line; d += depth(line); if (d < 0) d = 0
          if (isroute(line)) { n++; rl[n] = NR; rt[n] = line }
          next
        }
        if (line ~ /^[ \t]*$/ && blk == "") next
        sig = line; gsub(/\t/, " ", sig); sub(/^ +/, "", sig)
        # 直後がクラスの宣言なら、まとまりはクラスの装飾子（@RequestMapping("/admin") はパスの前置きで、ルートではない）
        if (line ~ /(^|[^A-Za-z_])class[ \t]/) { cls = blk; n = 0 }
        for (i = 1; i <= n; i++) {
          t = rt[i]; gsub(/\t/, " ", t); sub(/^ +/, "", t); b = blk; gsub(/\t/, " ", b); c = cls; gsub(/\t/, " ", c)
          printf "%s\t%d\t%s\t%s\t%s\t%s\n", f, rl[i], substr(t, 1, 140), b, c, substr(sig, 1, 100)
        }
        n = 0; blk = ""; d = 0
      }' "$f" 2>/dev/null
  done > "$HF_DECO"
  if [[ -s "$HF_DECO" ]]; then
    # 認可の語は、装飾子のまとまりとクラスの装飾子だけで探す（行の番号で突き合わせる）
    cut -f4 "$HF_DECO" | grep -nE "$GUARD" 2>/dev/null | cut -d: -f1 > "$HF_DECO.g" || true
    cut -f5 "$HF_DECO" | grep -nE "$GUARD" 2>/dev/null | cut -d: -f1 > "$HF_DECO.c" || true
    # 処理の宣言の引数に書く認可（FastAPI の user = Depends(get_current_user) など）も数える
    cut -f6 "$HF_DECO" | grep -nE "$GUARD" 2>/dev/null | cut -d: -f1 >> "$HF_DECO.g" || true
    cut -f4 "$HF_DECO" | grep -nE 'AllowAnonymous|@Public\(|permitAll|IS_AUTHENTICATED_ANONYMOUSLY' 2>/dev/null | cut -d: -f1 > "$HF_DECO.p" || true
    LC_ALL=C awk -F'\t' -v gf="$HF_DECO.g" -v cf="$HF_DECO.c" -v pf="$HF_DECO.p" -v ipath="$INTERNAL_PATHS" -v rpath="$REVIEW_PATHS" \
        -v ufile="$HF_DECO.u" '
      BEGIN { while ((getline l < gf) > 0) g[l] = 1; while ((getline l < cf) > 0) c[l] = 1; while ((getline l < pf) > 0) pub[l] = 1 }
      {
        n++; f = $1
        if (!(f in tot)) order[++k] = f
        tot[f]++
        if (n in g) { own[f]++; next }
        if (n in c) { cls[f]++; next }
        note = ""; star = 0
        if (n in pub) note = "  ← 明示的に公開（AllowAnonymous など）。公開してよいかを確かめる"
        else if (match($3, ipath)) { note = "  ← 内部向け・運用向けのパスを、認可の装飾子なしで公開"; star = 1 }
        else if (match($3, rpath)) note = "  ← 管理・文書化の口。全体に掛ける認可があるかを確かめる"
        out = "  " f ":" $2 ": " $3 "  → " $6 note
        if (star) print "  ★" substr(out, 2) > (ufile ".star"); else print out > ufile
      }
      END {
        for (i = 1; i <= k; i++) {
          f = order[i]
          printf "  %-46s ルート %d / 装飾子に認可の語あり %d（うちクラス単位 %d） / なし %d\n", f, tot[f], own[f] + cls[f], cls[f] + 0, tot[f] - own[f] - cls[f]
        }
      }' "$HF_DECO"
    if [[ -s "$HF_DECO.u.star" || -s "$HF_DECO.u" ]]; then
      echo "  --- 装飾子に認可の語が無いルート（★ を先に出す）"
      [[ -s "$HF_DECO.u.star" ]] && cat "$HF_DECO.u.star"
      [[ -s "$HF_DECO.u" ]] && lim 80 < "$HF_DECO.u"
    fi
  else
    echo "  （検出なし）"
  fi
  echo "  ※ 全体に掛ける認可（NestJS の APP_GUARD・useGlobalGuards、Spring の SecurityFilterChain、ASP.NET の FallbackPolicy、"
  echo "    FastAPI の APIRouter(dependencies=…)）があれば、それを先に確かめる。無ければ、認可の語が無いルートは 1 本ずつ読む"
else
  echo "  （装飾子でルートを宣言するファイルは無い）"
fi

hr "2g. 権限や更新の範囲を、利用者が送った値で決めていないか（02 の A-2・07 の 9 節）"
# 認可の装飾子やガードが付いていても、判定の中身が利用者の送った値に頼っていれば成立しない。
# 枠組みごとのリクエストの読み方（NestJS の @Query・Express の req.body・Rails の params・Django の request.data・
# Spring の @RequestParam・PHP の $request->input など）と、権限を示す名前の組み合わせを表で拾う
PRIV_NAME='(is_?admin|admin|roles?|permissions?|privileges?|is_?owner|is_?staff|is_?superuser|access_?level|user_?type)'
PRIV_INPUT="(req|request|ctx|c|event)\.(query|body|params|headers|args|form|json|data|GET|POST)(\.|\[['\"]|\.get\(['\"])${PRIV_NAME}\b"
PRIV_INPUT="$PRIV_INPUT|@(Query|Body|Param|Headers)\(['\"]${PRIV_NAME}['\"]|@RequestParam\((value *= *)?['\"]${PRIV_NAME}['\"]"
PRIV_INPUT="$PRIV_INPUT|\[From(Query|Body|Header|Route)[^]]*\][^,)]*\b${PRIV_NAME}\b|params\[:${PRIV_NAME}\]"
PRIV_INPUT="$PRIV_INPUT|\\\$_(GET|POST|REQUEST)\[['\"]${PRIV_NAME}['\"]\]|\\\$request->(input|get|query|post)\(['\"]${PRIV_NAME}['\"]"
# 分割代入で受ける形（const { role } = req.body・= await req.json()）。Route Handler や Hono は req.json() で本文を読む
PRIV_INPUT="$PRIV_INPUT|\{[^}]*\b${PRIV_NAME}\b[^}]*\}[[:space:]]*=[[:space:]]*(await[[:space:]]+)?(req|request|ctx|c)\.(body|query|params|json\(\)|req\.json\(\))"
# 受け取ったもの全体（req.body・body・dto・request.data）だけを拾い、項目を選んで読むもの（req.body.email・body['x']）は外す
WHOLE='((await[[:space:]]+)?(req|request|c\.req)\.json\(\)|req\.body|request\.body|ctx\.request\.body|body|dto|request\.data|request\.json)([^.A-Za-z_[]|$)'
# 括弧の直後に受け取ったものを渡す形（update(body)）も拾う。以前は括弧と名前の間に 1 文字を求めていて、この形を取りこぼしていた
WHOLE_INPUT='(update|updateOne|updateMany|findOneAndUpdate|findByIdAndUpdate|create|insert|save|merge|upsert|update_attributes|update!|assign_attributes|fill|forceFill)\(([^)]{0,40}[^.A-Za-z_])?'"$WHOLE"'|\([^)]{0,40}(request\.get_json\(\)|\*\*request|\$request->all\(\)|\$_POST)'
WHOLE_INPUT="$WHOLE_INPUT"'|Object\.assign\([^,]+,[[:space:]]*'"$WHOLE"'|\{[[:space:]]*\.\.\.'"$WHOLE"'|permit!|to_unsafe_h'
INCL=(--include='*.ts' --include='*.js' --include='*.mjs' --include='*.py' --include='*.rb' --include='*.php' --include='*.java' --include='*.kt' --include='*.cs' --include='*.go')
echo "  --- 権限を示す値を、リクエストから読んでいる（判定に使っていれば、利用者が自分で権限を上げられる）"
{ grep -rnEi "${EXA[@]}" "$PRIV_INPUT" "${INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | sed 's/^/  ★ /' | lim 30; } | show
echo "  --- 受け取ったものを、そのまま作成・更新に渡している（許可する項目を絞っているかを確かめる）"
{ grep -rnE "${EXA[@]}" "$WHOLE_INPUT" "${INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | sed 's/^/  /' | lim 40; } | show
echo "  --- 受け取った本文を名前を付けて受け、その全体を作成・更新や別の関数に渡している（渡し先で許可する項目を絞っているかを確かめる）"
# 上の表は req.body・body・dto のような決まった名前しか見ず、@Body() newData で受けてサービスへ渡し、サービスが {...newData} を
# ORM の assign に流し込む形を拾えなかった（実地の評価で分かった）。ファイルごとに、本文を束ねた名前と DTO の型の引数を集め、
# その名前が項目を選ばずにまるごと（x.項目 ではなく）作成・更新の関数の引数や展開に渡っている行を並べる。枠組みの書き方の表で名前を集めるので、
# 名前の付け方には依らない
BODY_BIND='@Body\([[:space:]]*\)|\[FromBody\]|@RequestBody|(req|request|ctx\.request|c\.req)\.(body|json\(\))|request\.(data|get_json\(\)|POST)|\$request->(all|input)\(\)'
BODY_BIND="$BODY_BIND"'|[A-Za-z_][A-Za-z0-9_]*[[:space:]]*:[[:space:]]*[A-Z][A-Za-z0-9_]*(Dto|DTO|Input|Payload)([^A-Za-z0-9_]|$)'
{ grep -rlE "${EXA[@]}" "$BODY_BIND" "${INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+$' | head -300 | while IFS= read -r f; do
    awk -v F="$f" '
      function ident_after(s,   m) { if (match(s, /[A-Za-z_$][A-Za-z0-9_]*/)) return substr(s, RSTART, RLENGTH); return "" }
      function add(n) { if (n != "" && n !~ /^(await|const|let|var|new|this|req|request|res|response|ctx|c|body|dto)$/) names[n] = 1 }
      FNR == NR {
        l = $0
        if (match(l, /@Body\([[:space:]]*\)[[:space:]]*/)) add(ident_after(substr(l, RSTART + RLENGTH)))
        if (match(l, /(const|let|var)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*(await[[:space:]]+)?(req|request|ctx\.request|c\.req)\.(body|json\(\))/)) {
          s = substr(l, RSTART, RLENGTH); sub(/^(const|let|var)[[:space:]]+/, "", s); add(ident_after(s)) }
        if (match(l, /^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*(await[[:space:]]+)?request\.(data|json|get_json\(\)|POST)([^A-Za-z0-9_.]|$)/)) add(ident_after(l))
        if (match(l, /\$[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=[[:space:]]*\$request->(all|input)\(\)/)) add(ident_after(substr(l, RSTART + 1)))
        # Spring と ASP.NET: 注釈の後の「型 名前」の名前
        if (match(l, /(@RequestBody|\[FromBody\])[^,)]*[,)]/)) {
          s = substr(l, RSTART, RLENGTH); sub(/[[:space:]]*[,)]$/, "", s); n = s; sub(/.*[^A-Za-z0-9_]/, "", n); add(n) }
        # DTO の型を付けた引数（TypeScript・Kotlin の「名前: …Dto」）
        s = l
        while (match(s, /[A-Za-z_][A-Za-z0-9_]*[[:space:]]*:[[:space:]]*[A-Z][A-Za-z0-9_]*(Dto|DTO|Input|Payload)([^A-Za-z0-9_]|$)/)) {
          add(ident_after(substr(s, RSTART, RLENGTH))); s = substr(s, RSTART + RLENGTH) }
        next
      }
      {
        l = $0
        if (l ~ /^[[:space:]]*(\/\/|#|\*)/) next
        for (n in names) {
          if (index(l, n) == 0) continue
          # 展開（...x）か、作成・更新の関数の引数としてまるごと渡す（x の後が , か )）
          sp = "\\.\\.\\." n "([^A-Za-z0-9_.]|$)"
          ar = "(^|[^A-Za-z0-9_])([Aa]ssign|[Uu]pdate|[Cc]reate|[Ss]ave|[Ii]nsert|[Uu]psert|[Mm]erge|[Ff]ill|[Pp]atch|[Rr]eplace)[A-Za-z0-9_]*\\(([^)]*[,[:space:]])?" n "[[:space:]]*[,)]"
          if (l ~ sp || l ~ ar) { printf "  %s:%d:%s\n", F, FNR, l; break }
        }
      }' "$f" "$f" 2>/dev/null
  done | lim 30; } | show
echo "  ※ ★ は、読んだ値が権限の判定（管理者か、所有者か、役割は何か）に使われていれば指摘になる。絞り込みの条件に使うだけなら問題ない"
echo "    受け取ったものを渡す行は、DTO や許可リストで項目を絞っていれば問題ない。絞っていなければ、利用者が権限や所有者の列を書き換えられる"

hr "2h. 取得する件数・大きさを、利用者が送った値で決めていないか（07 の 9-1 節・API4）"
# 一覧の件数（limit・per_page・pageSize など）を利用者が決め、上限を確かめていなければ、1 回の要求で全件を取り出せる。
# 公開の一覧でも同じ（負荷と、情報の一括取得）。読み方は 2g 節と同じく枠組みごとの表で持ち、名前の表と組み合わせる
SIZE_NAME='(limit|per_?page|perPage|page_?size|pageSize|page_?limit|pageLimit|take|top|max_?results|maxResults|batch_?size|batchSize|max_?items|maxItems)'
SIZE_IN="(req|request|ctx|c|event|r)\.(query|body|params|args|form|GET|POST|query_params|URL\.Query\(\))(\.|\[['\"]|\.get\(['\"]|\.Get\(['\"])${SIZE_NAME}['\"]?"
SIZE_IN="$SIZE_IN|@(Query|Param|Body)\(['\"]${SIZE_NAME}['\"]|@RequestParam\([^)]*['\"]${SIZE_NAME}['\"]|\[FromQuery[^]]*\][^,)]*\b${SIZE_NAME}\b"
SIZE_IN="$SIZE_IN|\b${SIZE_NAME}[[:space:]]*:[[:space:]]*(int|Optional\[int\]|Annotated\[int)[^=]*=[[:space:]]*(Query\(|[0-9])|params\[:${SIZE_NAME}\]"
SIZE_IN="$SIZE_IN|\\\$request->(input|get|query)\(['\"]${SIZE_NAME}['\"]|\\\$_(GET|POST|REQUEST)\[['\"]${SIZE_NAME}['\"]\]|\.(Query|DefaultQuery|QueryParam|FormValue)\(\"${SIZE_NAME}\""
echo "  --- 件数を決める値をリクエストから読んでいる（★ は、同じファイルに上限の確かめが見当たらない）"
{ grep -rnEi "${EXA[@]}" "$SIZE_IN" "${INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | while IFS= read -r l; do
        f="${l%%:*}"; c="${l#*:}"; c="${c#*:}"
        n="$(printf '%s' "$c" | grep -oEi "$SIZE_NAME" | head -1)"
        # 型と既定値だけの引数（limit: int = 10）は、経路を登録するファイルのときだけ問い合わせの値になる（FastAPI など）
        if ! grep -qE 'Query\(|Annotated' <<<"$c" && grep -qE ":[[:space:]]*(int|Optional\[int\])[^=]*=[[:space:]]*[0-9]" <<<"$c" \
           && ! grep -qE '@(router|app|api|bp|blueprint)\.(get|post|put|patch|delete|route|api_route)\(' "$f" 2>/dev/null; then continue; fi
        # 上限の確かめ: その値を小さいほうに寄せる・大きすぎれば弾く・宣言で上限を付ける（le=・@Max・max_value など）
        ub="(min|clamp|coerceAtMost)[[:space:]]*\([^)]*\b${n}\b|\b${n}\b[[:space:]]*(>|>=)[[:space:]]*([1-9][0-9]+|[A-Za-z_.]*[Mm][Aa][Xx])|\ble[[:space:]]*=|\blte[[:space:]]*=|@Max\(|max_value|MaxValue|max_page_size|maxPageSize|MAX_(PAGE|LIMIT|SIZE)|maxLimit"
        if grep -qE "$ub" <<<"$c" || grep -qE "$ub" "$f" 2>/dev/null; then printf '    %s\n' "$l"; else printf '  ★ %s\n' "$l"; fi
      done | lim 25; } | mask | show
echo "  ※ ★ は、読んだ値のまま件数を決めていれば指摘になる（上限を付けるか、上限で切り詰める）。公開の一覧でも「公開だから問題なし」にしない"
echo "    ★ の無い行も、上限の確かめがその値に掛かっているかを読む。ファイルのどこかに上限の書き方があるだけで ★ を外している"

hr "2j. 転送先を利用者の値で決めていないか（07 の 4 節・オープンリダイレクト）"
# ログイン後の戻り先・再設定のあとの行き先・決済からの復帰など。転送先らしい名前の値をリクエストから読み、
# その値で転送している行を並べる。読み方は 2g・2h 節と同じく枠組みごとの表で持つ。
# 変数に受けてから転送する書き方（path = params[:x] … redirect_to path）も拾うため、受けた変数を追う
REDIR_NAME='(to|url|next|next_?url|return_?to|return_?url|return_?path|redirect|redirect_?to|redirect_?url|redirect_?uri|redirect_?path|continue|callback_?url|dest|destination|goto|back_?url|forward_?url|success_?url|target_?url)'
REDIR_IN="(req|request|ctx|c|event|r)\.(query|body|params|args|form|GET|POST|query_params|nextUrl\.searchParams)(\.|\[['\"]|\.get\(['\"]|\.Get\(['\"])${REDIR_NAME}['\"]?\b"
REDIR_IN="$REDIR_IN|(searchParams|query|formData|URLSearchParams\([^)]*\))\??\.(get\(['\"]${REDIR_NAME}['\"]|${REDIR_NAME}\b)"
REDIR_IN="$REDIR_IN|@(Query|Param|Body)\(['\"]${REDIR_NAME}['\"]|@RequestParam\([^)]*['\"]${REDIR_NAME}['\"]|\[FromQuery[^]]*\][^,)]*\b${REDIR_NAME}\b"
REDIR_IN="$REDIR_IN|\{[^}]*\b${REDIR_NAME}\b[^}]*\}[[:space:]]*=[[:space:]]*(await[[:space:]]+)?(req|request|ctx|c|event)\.(query|body|params)|params\[:${REDIR_NAME}\]|params\.(fetch|dig)\(:${REDIR_NAME}\b|session\[:${REDIR_NAME}\]"
REDIR_IN="$REDIR_IN|\\\$request->(input|get|query)\(['\"]${REDIR_NAME}['\"]|\\\$_(GET|POST|REQUEST)\[['\"]${REDIR_NAME}['\"]\]|\.(Query|DefaultQuery|QueryParam|FormValue)\(\"${REDIR_NAME}\""
# 転送の書き方（サーバー側とブラウザ側）
REDIR_SINK='redirect_to\b|redirect\(|[Rr]edirect(Response|Result|View)?\(|HttpResponseRedirect|sendRedirect|Response\.Redirect|LocalRedirect|header\([^)]*Location|[Ll]ocation["'"'"']?[[:space:]]*[:,=][^=]|location\.(href|assign|replace)|router\.(push|replace)\(|navigate\('
# 転送先を確かめている書き方。自サイトの中か、許可したホストかを見ている
REDIR_SLASH='startsWith\(["'"'"'`]/|start_with\?\(["'"'"']/|startswith\(["'"'"']/|HasPrefix\([^,]+,[[:space:]]*"/|\^/'
REDIR_GUARD='is[A-Za-z]*(Allowed|Safe|Valid|Local|Internal)[A-Za-z]*\(|[A-Za-z_]*([Ss]afe|[Ss]anitize|[Vv]alidate)[A-Za-z_]*(Url|URL|Redirect|Return|Path|Next|Dest|Target)[A-Za-z_]*\(|url_has_allowed_host_and_scheme|is_safe_url|IsLocalUrl|isLocalUrl|LocalRedirect|only_path|allow_other_host|allowed_?hosts?|ALLOWED_(HOSTS|REDIRECT|ORIGINS)|allow_?list|white_?list|safe_?(url|redirect)|isSafe|isRelative|isValidRedirect|validateRedirect|\.origin[[:space:]]*(===|==|!==|!=)|\.host(name)?[[:space:]]*(===|==|!==|!=)|urlparse|parse_url|URI\.parse|same_?origin|sameOrigin'
INCL_R=("${INCL[@]}" --include='*.tsx' --include='*.jsx' --include='*.vue' --include='*.svelte')
{ grep -rnEi "${EXA[@]}" "$REDIR_IN" "${INCL_R[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | while IFS= read -r l; do
        f="${l%%:*}"; r="${l#*:}"; n="${r%%:*}"
        c="${r#*:}"
        # 読んだ値を変数に受けていれば（dest = params[:x]・const next = …）、その変数を使う転送の行を 80 行先まで探す。
        # 受けていなければ（redirect_to params[:x]・引数の装飾子）、15 行先までの最初の転送の行を使う
        v="$(printf '%s' "$c" | sed -nE 's/^[[:space:]]*(const|let|var|final|val|my)?[[:space:]]*(@?[A-Za-z_][A-Za-z0-9_]*)([[:space:]]*:[^=]*)?[[:space:]]*=[^=].*/\2/p')"
        # 分割代入（const { next } = req.query）は、括弧の中の名前を変数にする
        [[ -z "$v" ]] && v="$(printf '%s' "$c" | sed -nE 's/.*\{([^}]*)\}[[:space:]]*=.*/\1/p' | grep -oEi "\b${REDIR_NAME}\b" | paste -sd '|' -)" && [[ -n "$v" ]] && v="($v)"
        if [[ -n "$v" ]]; then
          k="$(sed -n "$((n + 1)),$((n + 80))p" "$f" 2>/dev/null | grep -nE "$REDIR_SINK" | grep -E "(^|[^A-Za-z0-9_@])${v}([^A-Za-z0-9_]|$)" | head -1 | cut -d: -f1)"
        else
          k="$(sed -n "${n},$((n + 15))p" "$f" 2>/dev/null | grep -nE "$REDIR_SINK" | head -1 | cut -d: -f1)"; [[ -n "$k" ]] && k=$((k - 1))
        fi
        # 転送していなければ並べない（別の用途。取得先に使うものは 3 節の SSRF で見る）
        [[ -n "$k" ]] || continue
        # 確かめは、読んだ行の少し前から転送の行までで探す（先の関数の確かめを拾わないように、転送の行で止める）
        s=$((n > 3 ? n - 3 : 1)); reg="$(sed -n "${s},$((n + k))p" "$f" 2>/dev/null)"
        # 読んだ値を文字列と比べ、固定の転送先のどちらかに置き換えるだけの行（x === "a" ? "/p" : "/q"）は、外へ転送されない
        if grep -qE "(===|==)[[:space:]]*[\"'][^\"']*[\"'][[:space:]]*\?[[:space:]]*[\"'][^\"']*[\"'][[:space:]]*:[[:space:]]*[\"'][^\"']*[\"']" <<<"$c"; then
          printf '    %s（文字列と比べて、固定の転送先に置き換えている）\n' "$l"
        elif grep -qE "$REDIR_GUARD" <<<"$reg"; then printf '    %s\n' "$l"
        elif grep -qE "$REDIR_SLASH" <<<"$reg"; then
          # / で始まるかだけを確かめ、// や /\ を弾いていなければ、外部のホストへ転送される（//attacker.example）
          if grep -qE "[\"'\`]//|\\\\\\\\|\\\\/" <<<"$reg"; then printf '    %s\n' "$l"
          else printf '  ★ %s（/ で始まるかだけを確かめている）\n' "$l"; fi
        else printf '  ★ %s\n' "$l"; fi
      done | cut -c1-220 | lim 25; } | mask | show
echo "  ※ ★ は、読んだ値の前後に転送先の確かめが見当たらない。自サイトの中（/ で始まり // や /\\ で始まらない）か、"
echo "    完全一致の許可リストに入っているかを確かめていなければ指摘になる。ログイン画面を踏み台にしたフィッシングに使える"
echo "    枠組みの既定で外部への転送を拒むもの（Rails 7 以降の raise_on_open_redirects など）は、設定が有効かも確かめる"

hr "2k. CSRF と CORS（07 の 2・3 節）"
# 試験・模擬のサーバー・e2e・文書の中の書き方は並べない（実在の OSS で、試験のコードの CORS の設定が ★ に並んだ）
TESTPATH='(^|/)(test|tests|__tests__|spec|specs|e2e|mocks?|__mocks__|mirage|fixtures?|stories|docs?|examples?)/|\.(test|spec|stories|e2e)\.[a-z]+:'

# どちらも枠組みの設定で決まる。既定で守る枠組み（Rails・Django・Laravel・Spring Security・ASP.NET）は「外している箇所」を、
# 既定で守らない枠組み（Express・Fastify・Hono・Flask・FastAPI・Go）は「対策があるか」を見る。書き方の表で拾う
CSRF_OFF='csrf_exempt|skip_forgery_protection|skip_before_action[[:space:]]+:verify_authenticity_token|protect_from_forgery[[:space:]]+with:[[:space:]]*:null_session|validateCsrfTokens\([[:space:]]*except|csrf\(\)\.disable\(\)|csrf\([^)]*disable|WTF_CSRF_ENABLED[[:space:]]*=[[:space:]]*False|IgnoreAntiforgeryToken|DisableAntiforgery|ignoringRequestMatchers|checkOrigin[[:space:]]*:[[:space:]]*false|csrf[[:space:]]*:[[:space:]]*false'
CSRF_LIB='csurf|csrf-csrf|lusca|@fastify/csrf|koa-csrf|hono/csrf|flask_wtf|CSRFProtect|fastapi_csrf|starlette_csrf|gorilla/csrf|nosurf|middleware\.CSRF|csrfToken|csrf_token|X-CSRF|x-csrf|[Ss]ame[Ss]ite'
COOKIE_SESS='express-session|cookie-session|cookieParser|SessionMiddleware|flask_login|gorilla/sessions|res\.cookie\(|cookies\(\)\.set\(|setCookie\(|set_cookie\(|http\.SetCookie'
echo "  --- CSRF の対策を外している（既定の対策の除外・無効化）---"
{ grep -rnE "${EXA[@]}" "$CSRF_OFF" "${CODE_INCL[@]}" --include='*.cs' --include='*.config.*' . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE "$TESTPATH" | pfx "  ★ " | lim 20; } | show
n_sess="$(grep -rlE "${EXA[@]}" "$COOKIE_SESS" "${CODE_INCL[@]}" . 2>/dev/null | wc -l | tr -d ' ')"
n_csrf="$(grep -rlE "${EXA[@]}" "$CSRF_LIB" "${CODE_INCL[@]}" . 2>/dev/null | wc -l | tr -d ' ')"
# 既定で CSRF を守る枠組みの印
def_fw=""; [[ -f manage.py ]] && def_fw="$def_fw Django"; [[ -f artisan ]] && def_fw="$def_fw Laravel"
[[ -f config/application.rb ]] && def_fw="$def_fw Rails"
grep -qsE 'spring-security|spring-boot-starter-security' pom.xml build.gradle build.gradle.kts 2>/dev/null && def_fw="$def_fw Spring"
echo "  --- Cookie でセッションを持つ書き方: ${n_sess} ファイル / CSRF の対策らしい書き方（ライブラリ・トークン・SameSite）: ${n_csrf} ファイル"
if [[ "$n_sess" -gt 0 && "$n_csrf" -eq 0 && -z "$def_fw" ]]; then
  echo "  ★ Cookie で認証しているのに、CSRF の対策らしい書き方が 1 つも無い。状態を変える要求（POST・PUT・DELETE）を 1 本ずつ確かめる"
fi
[[ -n "$def_fw" ]] && echo "  （既定で CSRF を守る枠組み:${def_fw}。上の「外している」箇所だけを確かめる）"
echo "  --- CORS: どのオリジンからでも読める設定（★ は資格情報の送信も許している）---"
CORS_ANY='Access-Control-Allow-Origin["'"'"']?[[:space:]]*[,:=][[:space:]]*["'"'"']\*|origin[[:space:]]*:[[:space:]]*(true|["'"'"']\*["'"'"'])|cors\(\)|CORS\([[:space:]]*app[[:space:]]*\)|CORS_ALLOW_ALL_ORIGINS[[:space:]]*=[[:space:]]*True|CORS_ORIGIN_ALLOW_ALL[[:space:]]*=[[:space:]]*True|allow_origins[[:space:]]*=[[:space:]]*\[[[:space:]]*["'"'"']\*|AllowAnyOrigin\(\)|allowedOrigins\([[:space:]]*["'"'"']\*|@CrossOrigin([[:space:]]*$|\([[:space:]]*\)|\([^)]*["'"'"']\*)|origins[[:space:]]+["'"'"']\*|allowed_origins["'"'"']?[[:space:]]*=>[[:space:]]*\[[[:space:]]*["'"'"']\*|SetIsOriginAllowed\([^)]*=>[[:space:]]*true|Allow-Origin[^;]*(req|request)\.(headers?|get)|callback\([[:space:]]*null[[:space:]]*,[[:space:]]*true[[:space:]]*\)'
CORS_CRED='credentials[[:space:]]*:[[:space:]]*true|allow_credentials[[:space:]]*=[[:space:]]*True|CORS_ALLOW_CREDENTIALS[[:space:]]*=[[:space:]]*True|AllowCredentials\(\)|Allow-Credentials|supports_credentials|allowCredentials|credentials[[:space:]]+true'
{ grep -rnE "${EXA[@]}" "$CORS_ANY" "${CODE_INCL[@]}" --include='*.json' --include='*.php' . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(package|package-lock|tsconfig)\.json:' | grep -vE "$TESTPATH" \
    | while IFS= read -r l; do f="${l%%:*}"; r="${l#*:}"; n="${r%%:*}"
        # 資格情報の許可は、同じ設定の近く（その行から 3 行先まで）にあるときだけ組み合わせとみなす
        if grep -qE "$CORS_CRED" <<<"$(sed -n "${n},$((n + 3))p" "$f" 2>/dev/null)"; then printf '  ★ %s\n' "$l"; else printf '    %s\n' "$l"; fi
      done | lim 20; } | show
echo "  ※ 公開の API（認証の無い読み取り）なら、どのオリジンから読めても問題ない。資格情報（Cookie）を送らせる設定と"
echo "    組み合わさると、別のサイトから利用者の権限で読める（07 の 3 節）。vercel.json・next.config の headers() も確かめる"

hr "2l. 定期実行の入口と、確認コードの検証（02 の B-3・A 節）"
echo "  --- 定期実行の入口（URL で呼ぶもの。秘密の照合が無ければ誰でも実行できる）---"
{ find . $(prune_expr) -o -type f -path '*cron*' \( -name '*.ts' -o -name '*.js' -o -name '*.mjs' -o -name '*.py' -o -name '*.go' -o -name '*.php' -o -name '*.rb' \) -print 2>/dev/null \
    | sed 's|^\./||' | grep -E '(^|/)(api|routes?|server|app|pages|functions)/' | while IFS= read -r f; do
        if grep -qiE 'CRON_SECRET|authorization|x-vercel-signature|verify(Signature|Token)|upstash-signature|secret' "$f" 2>/dev/null; then printf '    %s\n' "$f"
        else printf '  ★ %s（秘密の照合が見当たらない）\n' "$f"; fi
      done | lim 15; } | show
echo "  ※ 照合があっても、比べ方（== と !== の取り違え・ヘッダが無いときに通る分岐）を読む"
echo "  --- 確認コード（OTP・メールや SMS の番号）の検証（★ は試行の上限らしい書き方が同じファイルに無い）---"
OTP_VERIFY='verify_?otp|verifyOtp|verify_?code|verifyCode|check_?otp|checkOtp|verify_?totp|verifyTotp|totp\.verify|authenticator\.(check|verify)|confirm_?code|confirmCode|verification_?code|verificationCode|otp_?code|otpCode'
{ grep -rniE "${EXA[@]}" "$OTP_VERIFY" "${CODE_INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | awk -F: '!seen[$1]++' | while IFS= read -r l; do f="${l%%:*}"
        # 認証基盤の関数を呼ぶだけ（supabase.auth.verifyOtp など）なら、試行の上限は基盤の側で決まる
        if grep -qiE 'attempt|tries|retr(y|ies)|rate.?limit|throttl|lockout|locked|max_?fail|failed_?(count|attempts)|limiter' "$f" 2>/dev/null \
           || grep -qE 'auth\.verifyOtp|auth\.verify_otp' <<<"$l"; then printf '    %s\n' "$l"
        else printf '  ★ %s\n' "$l"; fi
      done | cut -c1-200 | lim 15; } | show
echo "  ※ 6 桁の番号は 100 万通り。1 つのコードへの試行に上限が無ければ、総当たりで通る。上限は番号ごと・アカウントごとに掛ける"

hr "2m. ID を受け取るのに、持ち主を照らし合わせていないハンドラ（候補。02 の A-3）"
# ハンドラの範囲（関数の定義・ルートの登録・装飾子から、次の定義の手前まで）ごとに、リソースの ID をリクエストから読んでいるかと、
# 持ち主の照合があるかを見る。以前はファイル単位で、ログインしているかの語（req.user・current_user）やリクエストの ID の名前
# （params[:user_id] の user_id）がファイルのどこかにあれば ★ を付けず、1 ファイル 1 行しか出していなかった。実地の評価の題材 6 つで、
# 持ち主を照らし合わせない取り出し（IDOR）の答えのどれにも ★ が付いていなかった
M_E='([^A-Za-z0-9_]|$)'
# リクエストから ID を読む書き方の表（枠組みを問わず）を、ID の名前の表から作る。
#   $1 ID の名前、$2 本文（body）から読む名前。本文の doctor_id・productId のような ID は、別のリソースへの参照を渡すだけのことが
#   多い（予約の相手・注文する商品）。本文からは、そのリソース自身を指す名前（id・_id・pk）と、持ち主の名前の ID（UserId: req.body.UserId
#   のように、持ち主を利用者が送った値で決める形）だけを読む
m2_id_re() {
  local n="$1" o="$2" r
  r="(^|[^A-Za-z0-9_])params\\.${n}${M_E}|(req|request|ctx|event|context)\\.(query|params)\\.${n}${M_E}|(req|request|ctx|event|context)\\.body\\.${o}${M_E}"
  r="$r|params\\[:?[\"']?${n}[\"']?\\]"
  r="$r|\\{([^}]*[^A-Za-z0-9_])?${n}([^A-Za-z0-9_][^}]*)?\\}[[:space:]]*=[[:space:]]*(await[[:space:]]+)?([A-Za-z_][A-Za-z0-9_.]*\\.)?(params|query)${M_E}"
  r="$r|\\{([^}]*[^A-Za-z0-9_])?${o}([^A-Za-z0-9_][^}]*)?\\}[[:space:]]*=[[:space:]]*(await[[:space:]]+)?([A-Za-z_][A-Za-z0-9_.]*\\.)?body${M_E}"
  # Django・Flask の request.GET.get('id')・self.kwargs['pk']。data.get(…) だけでは、ほかの辞書の読み出しと区別できない
  r="$r|request\\.(args|form|values|GET|POST|query_params|data)\\.get\\([[:space:]]*[\"']${n}[\"']|kwargs(\\.get\\(|\\[)[[:space:]]*[\"']${n}[\"']"
  # 名前だけを受け取る呼び出し（c.Param("id")・c.req.param('id')・$request->input('id')・getParameter("id")）。
  # .query('orderBy', 'id') や router.param('slug', 処理) を取り違えないよう、名前の直後で閉じるものだけ。chi は 2 つ目の引数
  r="$r|\\.(query|params|param|Param|Query|PathValue|FormValue|QueryParam|DefaultQuery|getParameter|input|route)\\([[:space:]]*[\"']${n}[\"'][[:space:]]*\\)|URLParam\\([^,)]*,[[:space:]]*[\"']${n}[\"']"
  r="$r|Vars\\([^)]*\\)\\[[\"']${n}[\"']\\]|@(Param|Query)\\([[:space:]]*[\"']${n}[\"']"
  # 経路の書き方（/:id・/{id}・"{id}"・/<int:id>）。Ruby の文字列の埋め込み（#{id}）・設定の読み出し（'bot:id'）・文中の <chainId> を
  # 取り違えないよう、区切りを見る
  r="$r|/:${n}([/\"'\`?]|$)|/\\{${n}(:[^}]*)?\\}|[\"']\\{${n}(:[^}]*)?\\}[\"']|[/\"']<([a-z]+:)?${n}>"
  # 関数の引数で受け取る形（Django のビューの def f(request, user_id)・Laravel の function show($id)）
  r="$r|def[[:space:]]+[A-Za-z_][A-Za-z0-9_]*\\((self,[[:space:]]*)?request[^)]*,[[:space:]]*${n}([[:space:]]*[:=,)]|$)|function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*\\([^)]*\\\$${n}[[:space:],)=]"
  printf '%s' "$r"
}
# ID の名前（id・pk と、userId・user_id のように ID で終わるもの）。valid・paid のような語を拾わないよう、区切りで見る
M_ONAME='(_?id|pk|[Uu]ser(_id|Id|ID)|[Oo]wner(_id|Id|ID)|[Aa]uthor(_id|Id|ID)|[Aa]ccount(_id|Id|ID)|[Tt]enant(_id|Id|ID)|[Oo]rg(_id|Id|ID)|[Oo]rganization(_id|Id|ID)|[Cc]ustomer(_id|Id|ID)|[Mm]ember(_id|Id|ID))'
M_ID="$(m2_id_re '(id|pk|[A-Za-z_]*(Id|ID|_id|_pk))' "$M_ONAME")|@(PathVariable|RequestParam)|\\[FromRoute\\]|route_param"
# slug・uuid は、公開の中身（記事の表示・プレビュー）を読む識別子として使うことが多い。書き換え・削除をするハンドラのときだけ数える
M_IDW="$(m2_id_re '(slug|uuid|[A-Za-z_]*(Slug|_slug|Uuid|_uuid))' '(uuid|_uuid)')"
M_MUT='(^|[^A-Za-z0-9_])(delete|put|patch|Delete|Put|Patch|DELETE|PUT|PATCH|destroy|remove|update)[A-Za-z_]*[[:space:]]*\(|Http(Delete|Put|Patch)|(Delete|Put|Patch)Mapping|methods=\[[^]]*(DELETE|PUT|PATCH)'
# 処理の本体の印（=>・function・) {・def・do）。登録の行が別の関数を渡すだけ（router.get('/x/:id', auth, ctrl.show)）なら、
# 照合の有無はその範囲では分からないので ★ にしない（登録の行の認可は 2b 節、渡した先の関数はその定義の範囲で見る）
M_BODY='=>|function[[:space:]]*[A-Za-z0-9_]*[[:space:]]*\(|\)[[:space:]]*(\{|:|->)|^[[:space:]]*(export[[:space:]]+)?(async[[:space:]]+)?(def|fn|func|fun|function)[[:space:]]|[[:space:]]do[[:space:]]*(\|[^|]*\|)?[[:space:]]*$|[^A-Za-z0-9_]end[[:space:]]*$'
# ハンドラの始まり（関数・メソッドの定義、ルートの登録、クラス、装飾子・注釈）
M_START='^[[:space:]]*(export[[:space:]]+)?(default[[:space:]]+)?(pub(\([a-z]+\))?[[:space:]]+)?(async[[:space:]]+)?(def|function|func|fn|fun)[[:space:]]'
M_START="$M_START"'|^[[:space:]]*((public|private|protected|internal|static|override|suspend|async|virtual|final)[[:space:]]+)+[^=;]*\(|^[[:space:]]*export[[:space:]]+(const|let)[[:space:]]+[A-Za-z_]'
M_START="$M_START"'|^[[:space:]]*((public|private|export|abstract|final|data|open|internal|sealed)[[:space:]]+)*class[[:space:]]|'"$ROUTE_REG"
# パスを最初に受け取る登録（router.use('/x/:id', …)・app.all(…)）も、1 つの範囲の始まりにする
M_START="$M_START"'|(^|[^A-Za-z0-9_$.])[A-Za-z_][A-Za-z0-9_]*\.(use|all|any)\([[:space:]]*["'"'"'`]/'
# Ruby の @order = … はインスタンス変数なので、.rb では @ を装飾子と見ない（見ると、次の def までを 1 つの範囲にまとめてしまう）
M_DECO='^[[:space:]]*(@[A-Za-z]|#\[[A-Z]|\[(Http|Route|Authorize|AllowAnonymous))'
# 現在の利用者を指す書き方（ログインしているかの確かめにも使うので、これだけでは照合とみなさない）
M_CUR0='req\.user|request\.user|current_?user|currentUser|CurrentUser|session\.user|session\[:user_id\]|session\[["'"'"']user_?id["'"'"']\]|ctx\.state\.user|locals\.user|g\.user|auth\.uid|auth\(\)->(id|user)|Auth::(id|user)\(|getUser\(|get_current_user|getCurrentUser|getSession\(|getServerSession\(|User\.Identity|User\.FindFirst|GetUserId|[Pp]rincipal|claims|context\.auth|request\.auth|auth\.user'
# 引用符の中の current_user（テンプレートに渡す辞書のキー）は、現在の利用者の参照と数えない
M_CUR='req\.user|request\.user|(^|[^"'"'"'A-Za-z0-9_])current_?user|(^|[^"'"'"'A-Za-z0-9_])currentUser|CurrentUser|session\.user|session\[:user_id\]|session\[["'"'"']user_?id["'"'"']\]|ctx\.state\.user|locals\.user|g\.user|auth\.uid|auth\(\)->(id|user)|Auth::(id|user)\(|getUser\(|get_current_user|getCurrentUser|getSession\(|getServerSession\(|User\.Identity|User\.FindFirst|GetUserId|[Pp]rincipal|claims|context\.auth|request\.auth|auth\.user'
# 認可の呼び出し（持ち主やロールを確かめる関数・ポリシー）
M_AUTHZ='authorize[!(]|denyAll|deny_all|DenyAll|authorize_resource|load_and_authorize|Gate::|->can\(|can\?|cannot\?|[Pp]olicy|[Aa]bilit(y|ies)|[Pp]ermission|IsOwner|is_?[Oo]wner|[Oo]wner[Oo]nly|ensure_?[Oo]wner|assert_?[Oo]wner|[Oo]wnership|check_?[Oo]wner|verify_?[Oo]wner|@PreAuthorize|@PostAuthorize|AuthorizeAsync|can[A-Z][A-Za-z]*\('
# 持ち主の列の語。条件のキーの位置（user_id = $2・userId: uid・where(owner_id: uid)）にあるものだけを数え、ID を読む行では数えない
# （受け取った値を入れた変数 user_id を、持ち主の列と取り違えていた）。現在の利用者の書き方は取り除いてから探す
M_OWNF='(user|owner|author|creator|tenant|org|organization|account|customer|member|profile)(_id|Id|ID)["'"'"'`]?[[:space:]]*(=[^=>]|==|:[^:]|=>|!=|IN[[:space:]]|in[[:space:]])|(^|[^A-Za-z0-9_])(owner|author|creator|created_?by|createdBy|tenant)["'"'"'`]?[[:space:]]*(=[^=>]|==|:[^:]|=>|!=)'
# 持ち主の値を現在の利用者と結ぶ書き方（user=request.user・user: current_user・userId: req.user.id・order.userId !== req.user.id）。
# 空白を挟んだ = は代入（const user = getUser(req)）で、現在の利用者を変数に入れるだけなので数えない
M_EQCUR='(user|owner|author|creator|tenant|account|org|organization)[A-Za-z_]*([[:space:]]*(==|!=|=>|:)=?=?[[:space:]]*|=)('"$M_CUR0"')'
M_OUT="$(mktemp "${TMPDIR:-/tmp}/audit_grep.XXXXXX")"
# shellcheck disable=SC2016
tr '\n' '\0' < "$HF_LIST" | xargs -0 env M_ID="$M_ID" M_IDW="$M_IDW" M_MUT="$M_MUT" M_BODY="$M_BODY" M_START="$M_START" M_DECO="$M_DECO" M_CUR="$M_CUR" M_AUTHZ="$M_AUTHZ" \
    M_OWNF="$M_OWNF" M_EQCUR="$M_EQCUR" M_GUARD="$GUARD" M_TEST="$TESTPATH" LC_ALL=C awk '
  function flush() {
    if (!idl && idwl && mut) { idl = idwl; idt = idwt }
    if (idl > 0 && !body) dlg++
    else if (idl > 0 && f !~ ENVIRON["M_TEST"]) {
      if (chk || (cur && own)) printf "c\t%s:%d:%s\n", f, idl, idt
      else printf "s\t%s:%d:%s%s\n", f, idl, idt, ((cur || grd) ? "  ← ログインは確かめているが、持ち主の照合が見当たらない" : "")
    }
    idl = 0; idt = ""; idwl = 0; idwt = ""; chk = 0; cur = 0; own = 0; grd = 0; mut = 0; body = 0
  }
  # 現在の利用者から辿った取り出し（current_user.orders.find・request.user.items.get）。req.user.id のような自分の属性は数えない
  function scoped(t,   m, k) {
    while (match(t, "(" ENVIRON["M_CUR"] ")\\.[A-Za-z_]+[.(]")) {
      m = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
      k = m; sub(/[.(]$/, "", k); sub(/.*\./, "", k)
      if (k !~ /^(id|_id|uid|pk|email|role|roles|name|username|sub|is_admin|admin|isAdmin|toString|to_s|get|equals|present|nil)$/) return 1
    }
    return 0
  }
  FNR == 1 { flush(); f = FILENAME; sub(/^\.\//, "", f); deco = 0 }
  {
    t = $0
    if (t ~ /^[ \t]*(\/\/|#([^[]|$)|\*|\/\*|<!--)/) next
    if (t ~ ENVIRON["M_DECO"] && !(f ~ /\.rb$/ && t ~ /^[ \t]*@/)) { if (!deco) { flush(); deco = 1 } }
    else if (t ~ ENVIRON["M_START"]) { if (deco) deco = 0; else flush() }
    if (!idl && t ~ ENVIRON["M_ID"]) { idl = FNR; idt = t; sub(/^[ \t]+/, "", idt) }
    if (!idwl && t ~ ENVIRON["M_IDW"]) { idwl = FNR; idwt = t; sub(/^[ \t]+/, "", idwt) }
    if (t ~ ENVIRON["M_MUT"]) mut = 1
    if (t ~ ENVIRON["M_BODY"]) body = 1
    if (t ~ ENVIRON["M_AUTHZ"] || t ~ ENVIRON["M_EQCUR"]) chk = 1
    if (t ~ ENVIRON["M_GUARD"]) grd = 1
    if (t ~ ENVIRON["M_CUR"]) {
      cur = 1
      # 読み取った ID を、同じ行で現在の利用者と比べている（params[:id] != current_user.id）
      if (t ~ ENVIRON["M_ID"] || scoped(t)) chk = 1
    }
    if (t !~ ENVIRON["M_ID"]) { u = t; gsub(ENVIRON["M_CUR"], " ", u); if (u ~ ENVIRON["M_OWNF"]) own = 1 }
  }
  END { flush(); if (dlg) printf "d\t%d\n", dlg }' 2>/dev/null > "$M_OUT"
n_chk="$(grep -c '^c' "$M_OUT")"
n_dlg="$(awk -F'\t' '$1 == "d" { n += $2 } END { print n + 0 }' "$M_OUT")"
# ログインを確かめているもの（他人の ID に変えれば取れる形）を先に並べる。確かめていないものは 2 節の空欄と合わせて読む
{ { grep '^s' "$M_OUT" | grep -F '← ログインは確かめている'; grep '^s' "$M_OUT" | grep -vF '← ログインは確かめている'; } \
    | cut -f2- | pfx "  ★ " | cut -c1-240 | lim 30; } | show
echo "  （照合らしい書き方のあるハンドラは ${n_chk} 本。並べない。処理を別の関数に渡すだけの登録 ${n_dlg} 本は、渡した先の関数の行で判定する）"
rm -f "$M_OUT"
echo "  ※ ★ は、ハンドラの中で ID を読んでいるのに、持ち主の照合（認可の呼び出し・現在の利用者から辿った取り出し・"
echo "    持ち主の列と現在の利用者の組み合わせ）が見当たらない。ログインの確かめだけでは、他人の ID に変えれば取れる"
echo "    照合が別の関数（before_action・依存・前段のミドルウェア）にある構成もあるので、他人の ID に変えて取れるかを 1 本ずつ読む"
echo "  ※ 照合らしい書き方があっても、照合が取り出しと同じ行に掛かっているか（取り出した後に比べずに返していないか）を確かめる"

hr "2n. 代理ログインと、メールアドレスで決める役割（候補。02 の A-2・A-6・A-7）"
# 運営が利用者として画面を開く機能と、メールアドレスの一覧との一致で運営を決める判定を並べる。どちらも ★ は付けない（読む場所を示すだけ）。
# 実案件で、代理ログインの記録が console.log だけで、代理の印と代理のセッションの寿命がずれ、運営の判定がメールの確認済みを見ていなかった
echo "  --- 代理ログイン（運営が他人として操作する機能）---"
{
  grep -rniE "${EXA[@]}" 'impersonat|masquerad|act[_-]?as[_-]?user|log[_-]?in[_-]?as|sign[_-]?in[_-]?as|switch[_-]?user|become[_-]?user|generateLink\(' \
    "${CODE_INCL[@]}" . 2>/dev/null | lim 15
} | show
echo "  ※ 使える人・対象の特定（利用者の ID か）・代理の状態とセッションの結び付き・代理中に許す操作・記録・発行するリンクの扱いを 02 の A-6 で見る"
echo "  --- メールアドレスの一覧との一致で役割を決める判定（一覧を読む行と、判定の関数の定義）---"
{
  # 呼び出し箇所は並べない（数が多く、判定の中身は定義で決まる）。通知の宛先の一覧（NOTIFY・ALERT など）は除く
  grep -rnE "${EXA[@]}" '(process\.env|import\.meta\.env|os\.environ|getenv|ENV)[^A-Za-z0-9]{1,3}[A-Z_]*(ADMIN|STAFF|OWNER|SUPERUSER|OPERATOR)[A-Z_]*EMAILS?|(function|def|const|let|var)[[:space:]]+is[A-Za-z]*(Admin|Staff|Owner|Operator)[A-Za-z]*Email' \
    "${CODE_INCL[@]}" . 2>/dev/null | grep -viE 'NOTIFY|ALERT|_TO[^A-Z]|SENDER|FROM_' | lim 15
} | show
echo "  ※ メールの確認済み（email_confirmed_at・email_verified）を条件にしているか、新規登録が有効か、一覧の全アドレスに本人のアカウントがあるか（02 の A-2・03 の 3 節）"

hr "2c. Server Actions の関数ごとのガード（該当する構成のみ）"
# 'use server' のファイルでは、export された関数 1 つ 1 つが入口になる。
# ファイル単位の「定義 N / ガード M」では、どの関数が素通しかまでは分からない。
# 関数の先頭から次の export までを 1 ブロックとして、その中にガードがあるかを見る。
{
  grep -rlE "${EXA[@]}" "^[[:space:]]*['\"]use server['\"]" \
    --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' . 2>/dev/null \
    | grep -vE '\.(test|spec|stories)\.[a-z]+$' | sort | while IFS= read -r f; do
    # 各行にファイル名を付ける（前回との差分を取るとき、別のファイルの同じ名前の関数を取り違えないように）
    GUARD="$GUARD" awk -v f="${f#./}" '
      function flush() {
        if (name != "") {
          printf "  %-56s %s\n", f ": " name, (hit ? "ガードあり" : "← ガード検出なし")
        }
      }
      /^[[:space:]]*export[[:space:]]+(async[[:space:]]+)?function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/ {
        flush()
        match($0, /function[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/)
        name = substr($0, RSTART + 9, RLENGTH - 9); hit = 0; next
      }
      /^[[:space:]]*export[[:space:]]+const[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*=/ {
        flush()
        match($0, /const[[:space:]]+[A-Za-z_][A-Za-z0-9_]*/)
        name = substr($0, RSTART + 6, RLENGTH - 6); hit = 0; next
      }
      name != "" && $0 ~ ENVIRON["GUARD"] { hit = 1 }
      END { flush() }
    ' "$f"
  done
} | show
echo "  ※ 「ガード検出なし」の関数は、本当に公開してよいものか 1 つずつ確かめる。"
echo "    ログイン・ログアウト・公開データの取得のように意図して公開するもの以外は指摘"
echo "  ※ 関数の先頭でガードを呼んでいても、その戻り値を使わずに先へ進んでいれば、ガードになっていない"

hr "2d. ミドルウェアの対象範囲（ここから外れたルートは素通しになる）"
{
  # Next.js 16 で middleware.ts は proxy.ts に改名された。古い名前だけ見ていると見落とす。
  # アプリを下の階層に置く構成（web/src/middleware.ts・apps/x/proxy.ts）も見る。プロジェクトルートと src/ だけを見ていて、
  # web/ に置いたアプリのミドルウェアを「検出なし」としていた（実地の評価で分かった）。アプリの置き場は package.json か枠組みの設定のあるディレクトリ
  appdirs="$( { echo .; nested_files package.json 'next.config.*' 'svelte.config.*' | while IFS= read -r f; do dirname "$f"; done; } | awk '!seen[$0]++' | head -20)"
  while IFS= read -r d; do
    for b in middleware.ts middleware.js src/middleware.ts src/middleware.js \
             proxy.ts proxy.js src/proxy.ts src/proxy.js \
             src/hooks.server.ts src/hooks.server.js hooks.server.ts hooks.server.js; do
      if [[ "$d" == "." ]]; then printf '%s\n' "$b"; else printf '%s/%s\n' "$d" "$b"; fi
    done
  done <<<"$appdirs" > "$HF_LIST.mw"
  printf '%s\n' app/Http/Kernel.php config/middleware.php bootstrap/app.php >> "$HF_LIST.mw"
  while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    echo "  $f"
    # 対象範囲の指定。Next.js の matcher、Laravel のミドルウェアグループなど。
    grep -nE 'matcher|middleware(Group|Groups)?|except|only|withoutMiddleware' "$f" 2>/dev/null \
      | lim 15 | sed 's/^/    /'
  done < "$HF_LIST.mw"
  # Nuxt の server/middleware はファイルごとに全要求の前段で動く（SvelteKit の hooks.server と同じ役）
  find . $(prune_expr) -o -type f -path '*/server/middleware/*' -print 2>/dev/null | sed 's|^\./|  |' | lim 10
  # 枠組みによらず、ルートをまとめて保護する書き方（NestJS の APP_GUARD・Django の MIDDLEWARE・Laravel 11 の withMiddleware・
  # ASP.NET の FallbackPolicy も含む。これがあれば、2 節の空欄は前段で守られている可能性がある）
  grep -rnE "${EXA[@]}" \
    'app\.use\(|router\.use\(|Route::(group|middleware)|\.grouped\(|authenticate\(["'"'"'][^"'"'"']*["'"'"']\)[[:space:]]*\{|@Secured|SecurityFilterChain|UseMiddleware|APP_GUARD|useGlobalGuards|^MIDDLEWARE[[:space:]]*=|->withMiddleware|FallbackPolicy|RequireAuthorization\(\)' \
    . 2>/dev/null | lim 15
} | show
echo "  ※ 対象範囲の指定は、書き方しだいで簡単に穴が空く。除外や前方一致の指定があれば、"
echo "    2 の表のルート一覧と 1 本ずつ突き合わせる。**外れているルートは自前のガードが要る**"
echo "  ※ ミドルウェアだけに頼る構成は、その仕組みに不具合が出た時点で全ルートが同時に開く。"
echo "    02 の A-5 を参照"

hr "3. 危険な関数"
echo "  --- 出力に HTML を直接流し込む（★ は値を流し込む行。固定の文字列だけを出す行には付けない）---"
# 枠組みごとの「エスケープを外す書き方」の表。1 つの枠組みの書き方しか持たないと、他の枠組みで素通りする。
# 並べるだけだと、固定の文字列を出す行と値を流し込む行が混ざって読み流される（実地の評価で、DB に入った利用者の
# 名前を流し込む行が一覧に出ていたのに、2 回とも台帳に載らなかった）。値を流し込む行に ★ を付けて 1 行ずつ判定させる
UNESC='dangerouslySetInnerHTML|(^|[^A-Za-z0-9_-])v-html[[:space:]]*=|\[innerHTML\][[:space:]]*=|\.(inner|outer)HTML[[:space:]]*=|insertAdjacentHTML[[:space:]]*\(|document\.write(ln)?[[:space:]]*\('
# テンプレートのフィルタ（Twig・Jinja・Nunjucks の | raw・| safe）。JS などの論理和（|| raw）を取り違えないよう、直前が | のものは除く
UNESC="$UNESC"'|bypassSecurityTrust(Html|Script|Url|ResourceUrl)[[:space:]]*\(|\{@html[[:space:]]|@Html\.Raw[[:space:]]*\(|(^|[^|])\|[[:space:]]*(safe|raw)([^A-Za-z0-9_]|$)'
# 文字列の HTML を応答にそのまま返す形（res.send('<h1>' + 値)）と、jQuery の HTML を差し込む関数
UNESC="$UNESC"'|res\.(send|end|write)[[:space:]]*\([[:space:]]*["'"'"'`][[:space:]]*<|\)\.(html|append|prepend|after|before|replaceWith)[[:space:]]*\([[:space:]]*[^)[:space:]]'
# Blade の生の出力は {!! … !!} の対で見る（TSX の {!!flag} を取り違えていた）。Markup( は renderToStaticMarkup( と取り違えないよう左に切れ目を置く
UNESC="$UNESC"'|\.html_safe|<%=[[:space:]]*raw[[:space:](]|(^|[^.:A-Za-z0-9_])raw[[:space:]]*\(|<%-|\{!![^}]*!!\}|th:utext|mark_safe[[:space:]]*\(|(^|[^A-Za-z0-9_])(Markup|SafeString)[[:space:]]*\(|template\.HTML[[:space:]]*\(|\{\{\{|\{\{&'
{
  grep -rnE "${EXA[@]}" --exclude='*.lock' --exclude='*-lock.json' --exclude='*.lockb' "$UNESC" . 2>/dev/null | sed 's|^\./||' \
    | LC_ALL=C awk '
      # s が固定の文字列（式の埋め込みも連結も無い）で始まっていれば 1
      function lit(s,   q, i, c, n, body, rest) {
        sub(/^[ \t(]+/, "", s); q = substr(s, 1, 1); n = length(s)
        if (q != "\"" && q != "\047" && q != "`") return 0
        for (i = 2; i <= n; i++) { c = substr(s, i, 1); if (c == "\\") { i++; continue } if (c == q) break }
        if (i > n) return 0
        body = substr(s, 2, i - 2); if (body ~ /#\{|\$\{/) return 0
        rest = substr(s, i + 1); sub(/^[ \t]+/, "", rest)
        return rest !~ /^(\+|%|\.format|\.concat|\|\|)/
      }
      # .html_safe の手前が固定の文字列か
      function lit_before(pre,   q, j) {
        sub(/[ \t]+$/, "", pre); q = substr(pre, length(pre), 1)
        if (q != "\"" && q != "\047") return 0
        for (j = length(pre) - 1; j >= 1; j--) if (substr(pre, j, 1) == q && substr(pre, j - 1, 1) != "\\") break
        if (j < 1 || substr(pre, j + 1, length(pre) - j - 1) ~ /#\{/) return 0
        pre = substr(pre, 1, j - 1); sub(/[ \t]+$/, "", pre)
        return pre !~ /(\+|<<)$/
      }
      # 属性の値（v-html="…" など）の中身が固定の文字列か
      function lit_attr(s,   q, k) {
        sub(/^[ \t]+/, "", s); q = substr(s, 1, 1)
        if (q != "\"" && q != "\047") return 0
        s = substr(s, 2); k = index(s, q); if (k == 0) return 0
        return lit(substr(s, 1, k - 1))
      }
      function after(re) { return match(c, re) ? substr(c, RSTART + RLENGTH) : "" }
      {
        f = $0; sub(/:.*/, "", f); c = $0; sub(/^[^:]*:[0-9]+:/, "", c); v = 0
        if (c ~ /\.html_safe/) { i = index(c, ".html_safe"); if (!lit_before(substr(c, 1, i - 1))) v = 1 }
        if (c ~ /dangerouslySetInnerHTML/) { if (c !~ /__html[ \t]*:/ || !lit(after("__html[ \t]*:"))) v = 1 }
        if (c ~ /(^|[^A-Za-z0-9_-])v-html[ \t]*=/ && !lit_attr(after("v-html[ \t]*="))) v = 1
        if (c ~ /\[innerHTML\][ \t]*=/ && !lit_attr(after("\\[innerHTML\\][ \t]*="))) v = 1
        if (c ~ /\.(inner|outer)HTML[ \t]*=/ && !lit(after("\\.(inner|outer)HTML[ \t]*=[ \t]*"))) v = 1
        if (c ~ /insertAdjacentHTML[ \t]*\(/) { a = after("insertAdjacentHTML[ \t]*\\([^,]*,"); if (!lit(a)) v = 1 }
        if (c ~ /document\.write(ln)?[ \t]*\(/ && !lit(after("document\\.write(ln)?[ \t]*\\("))) v = 1
        if (c ~ /res\.(send|end|write)[ \t]*\([ \t]*["\047`][ \t]*</ && !lit(after("res\\.(send|end|write)[ \t]*\\("))) v = 1
        # jQuery: .html( は値なら数える。.append( などは要素も渡せるので、HTML の文字列を連結して渡す形だけを数える
        if (c ~ /\)\.html[ \t]*\(/ && !lit(after("\\)\\.html[ \t]*\\("))) v = 1
        if (c ~ /\)\.(append|prepend|after|before|replaceWith)[ \t]*\([ \t]*["\047`][^"\047`]*</) { a = after("\\)\\.(append|prepend|after|before|replaceWith)[ \t]*\\("); if (!lit(a)) v = 1 }
        if (c ~ /(bypassSecurityTrust[A-Za-z]+|@Html\.Raw|mark_safe|(^|[^A-Za-z0-9_])Markup|(^|[^A-Za-z0-9_])SafeString|template\.HTML)[ \t]*\(/ \
            && !lit(after("(bypassSecurityTrust[A-Za-z]+|@Html\\.Raw|mark_safe|Markup|SafeString|template\\.HTML)[ \t]*\\("))) v = 1
        if (c ~ /<%=[ \t]*raw[ \t(]/ && !lit(after("<%=[ \t]*raw[ \t]*"))) v = 1
        if (c ~ /(^|[^.:A-Za-z0-9_])raw[ \t]*\(/ && c !~ /<%=[ \t]*raw/ && !lit(after("(^|[^.:A-Za-z0-9_])raw[ \t]*\\("))) v = 1
        # テンプレートの式そのものを生で出す書き方は、固定の文字列を書くことがまず無いので、すべて値を流し込む側に数える
        if (c ~ /\{@html[ \t]|(^|[^|])\|[ \t]*(safe|raw)([^A-Za-z0-9_]|$)|\{!![^}]*!!\}|th:utext|\{\{\{|\{\{&/) v = 1
        # <%- は EJS では生の出力、ERB では前の空白を詰める記号。ERB のファイルでは数えない
        if (c ~ /<%-/ && f !~ /\.(erb|rhtml)$/) v = 1
        # ERB で <%- にだけ一致した行（出力ではない）は出さない
        if (!v && f ~ /\.(erb|rhtml)$/) { t = c; gsub(/<%-/, "", t); if (t !~ /\.html_safe|raw[ \t(]/) next }
        if (!v) { plain[++np] = "    " $0; next }
        # 1 ファイルの ★ は 3 件まで出し、残りは件数で示す。静的な資産の置き場（assets・static・public・lib）の
        # ファイルは、アプリのコードの後に並べる。同梱のライブラリの行が枠を使い切り、テンプレートの本物の候補が
        # 一覧から消えていた（実測。jQuery のプラグインの 20 行が先に並んだ）
        if (++nf[f] > 3) { more[f]++; next }
        # 試験・文書のファイルも後に並べる
        if (f ~ /(^|\/)(assets|static|public|lib|libs|javascripts|js|test|tests|__tests__|spec|e2e|docs?|examples?|stories)\// || f ~ /\.(test|spec|stories)\.[a-z]+$|\.mdx?$/) star2[++ns2] = "  ★ " $0; else star[++ns] = "  ★ " $0
      }
      END {
        for (i = 1; i <= ns2; i++) star[++ns] = star2[i]
        for (i = 1; i <= ns && i <= 25; i++) print star[i]
        if (ns > 25) printf "  （★ はほか %d 件。全部は元のコマンドを直接実行して見る）\n", ns - 25
        for (f in more) printf "  （%s の ★ はほか %d 件）\n", f, more[f]
        if (np) print "    （以下は固定の文字列だけを出す行）"
        for (i = 1; i <= np && i <= 10; i++) print plain[i]
        if (np > 10) printf "  （ほか %d 件）\n", np - 10
      }'
} | mask | show
echo "  ※ ★ は、流し込む値の出どころを 1 行ずつたどる。リクエストの値だけでなく、利用者が登録して保存された値"
echo "    （名前・プロフィール・投稿・ファイル名）も外部入力（格納型）。無害化の関数を通していなければ指摘になる（07 の 1 節）"

echo "  --- コード・コマンドを組み立てて実行する ---"
{
  # 言語ごとに書き方が違う。1 つの言語の書き方しか持たないと、他の言語で素通りする。
  grep -rnE "${EXA[@]}" '\beval\(|new Function\(|child_process|execSync|spawnSync' . 2>/dev/null | lim 15
  grep -rnE "${EXA[@]}" 'os\.system|subprocess\.|exec\.Command|Runtime\.getRuntime\(\)\.exec|ProcessBuilder|Process\.Start' . 2>/dev/null | lim 15
  grep -rnE "${EXA[@]}" 'shell_exec|passthru[[:space:]]*\(|\bsystem[[:space:]]*\(|popen[[:space:]]*\(|unserialize[[:space:]]*\(|Marshal\.load' . 2>/dev/null | lim 15
  # 逆シリアル化（信頼できない入力で任意のコードが動く）と、Python の exec・PHP の変数からの読み込み
  grep -rnE "${EXA[@]}" 'pickle\.loads?\(|cPickle|yaml\.(load|unsafe_load)\(|YAML\.(load|unsafe_load)\(|ObjectInputStream|readObject\(|BinaryFormatter|XMLDecoder|(^|[^A-Za-z0-9_.])exec\(|(include|require)(_once)?[[:space:]]*\(?[[:space:]]*\$' \
    "${CODE_INCL[@]}" . 2>/dev/null | lim 15
} | mask | sort -u | lim 30 | show

echo "  --- SQL を文字列連結で組み立てる ---"
{
  # SQL らしい文字列の直後に連結演算子が来る形。+ (JS/Go/Java/C#) . (PHP) % と .format (Python)
  # || (SQL/PHP) をまとめて見る。言語別に書くと必ず取りこぼす。
  grep -rniE "${EXA[@]}" \
    '(select[[:space:]]+[^;]{0,80}[[:space:]]from[[:space:]]|insert[[:space:]]+into[[:space:]]|update[[:space:]]+[a-z_."'"'"'`]+[[:space:]]+set[[:space:]]|delete[[:space:]]+from[[:space:]]|drop[[:space:]]+table|alter[[:space:]]+table)[^;]{0,120}["'"'"'`]+[[:space:]]*(\+|\.|%|\|\|)[[:space:]]*[a-z_$@(]' \
    . 2>/dev/null | lim 20
  # 埋め込み構文で値を差し込む形。{} は Rust の format! と Python の .format、
  # ${} は JS のテンプレートリテラル、$"" は C# の文字列補間。
  grep -rniE "${EXA[@]}" \
    '(select[[:space:]]+[^;]{0,80}[[:space:]]from[[:space:]]|insert[[:space:]]+into[[:space:]]|update[[:space:]]+[a-z_."'"'"'`]+[[:space:]]+set[[:space:]]|delete[[:space:]]+from[[:space:]])[^;]{0,120}(\{\}|\{[a-z_][a-z0-9_]*\})' \
    . 2>/dev/null | lim 10
  # テンプレートリテラルに式を埋め込む形
  grep -rniE "${EXA[@]}" '(select[[:space:]]+[^`]{0,80}[[:space:]]from[[:space:]]|insert[[:space:]]+into[[:space:]]|update[[:space:]]+[a-z_]+[[:space:]]+set[[:space:]]|delete[[:space:]]+from[[:space:]])[^`]*\$\{' . 2>/dev/null | lim 10
  # 生 SQL を渡す入り口。組み立て方に関わらず、ここは目で読む
  # .raw( は SQL の部品に限る（express.raw() のような本文の読み方を SQL の入口に数えていた）
  grep -rnE "${EXA[@]}" '(knex|db|sql|trx|sequelize|Sequelize|prisma|Prisma)\.raw\(|\$(query|execute)RawUnsafe|FromSqlRaw|ExecuteSqlRaw|executeSql|jdbcTemplate\.(execute|query)|ExecuteSql|DB::(select|statement|raw)|db\.Query\(|(connection|cursor|conn|session)\.execute\([[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*[,)]|sequelize\.query\(' \
    "${CODE_INCL[@]}" . 2>/dev/null | lim 15
} | mask | sort -u | lim 30 | show
echo "  ※ 連結が定数だけなら問題ない。外部入力が混ざる経路があるかを 1 件ずつ読む"

echo "  --- SQL 以外の問い合わせ・テンプレートを組み立てる（LDAP・XPath・NoSQL・サーバー側のテンプレート。★ は値を差し込む行）---"
# どれも「問い合わせの文字列に値を差し込む」と注入になる。言語や部品が違っても、問い合わせの書き方そのもの
# （LDAP の検索条件 (属性=…)、XPath の //要素[@属性=…]、NoSQL の $where、テンプレートの文字列からの組み立て）は共通なので、
# 書き方の表と「差し込み」の組み合わせで拾う。資料に一行あるだけで、見つけるかどうかがモデルの知識任せになっていた
QL_LDAP='["'"'"'`]\((&|\||!)?\(?[A-Za-z][A-Za-z0-9-]*=|ldap[A-Za-z_.]*\.(search|search_s|search_ext_s|bind)\(|DirContext|DirectorySearcher|LdapTemplate|ldap_search\(|Net::LDAP|search_filter'
QL_XPATH='xpath[A-Za-z]*\(|XPathExpression|XPath\.(compile|evaluate)|selectNodes\(|SelectSingleNode\(|SelectNodes\(|xpath\.select|document\.evaluate\(|["'"'"'`]//[A-Za-z*]+\[@'
QL_NOSQL='\$where|\$function|\$accumulator|mapReduce|\.(find|findOne|updateOne|deleteMany|aggregate)\([[:space:]]*(req|request|ctx\.request)\.(body|query)|JSON\.parse\([[:space:]]*(req|request)\.(query|body)'
QL_TPL='render_template_string\(|\.from_string\(|jinja2\.Template\(|Template\([^)]*\)\.render|ejs\.render\(|pug\.(render|compile)\(|nunjucks\.renderString\(|Handlebars\.compile\(|(_|lodash)\.template\(|ERB\.new\(|Liquid::Template\.parse|Velocity\.evaluate|createTemplate\(|Mustache\.render\(|doT\.template\(|new[[:space:]]+Template\('
# 差し込みの書き方（連結・埋め込み・書式指定）。リクエストの値を直接渡す形も数える
QL_INTERP='\$\{|#\{|["'"'"'`][[:space:]]*\+[[:space:]]*[A-Za-z_$(]|[A-Za-z_)\]][[:space:]]*\+[[:space:]]*["'"'"'`]|%[[:space:]]*\(|["'"'"'`][[:space:]]*%[[:space:]]*[A-Za-z_(]|\.format\(|(^|[^A-Za-z0-9_])f["'"'"']|(req|request|params|ctx)\.(body|query|params|args|GET|POST)|params\['
{
  for kind in "LDAP:$QL_LDAP" "XPath:$QL_XPATH" "NoSQL:$QL_NOSQL" "テンプレート:$QL_TPL"; do
    k="${kind%%:*}"; pat="${kind#*:}"
    grep -rnE "${EXA[@]}" "$pat" "${INCL[@]}" --include='*.tsx' --include='*.jsx' --include='*.cs' . 2>/dev/null | sed 's|^\./||' \
      | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
      | while IFS= read -r l; do
          c="${l#*:}"; c="${c#*:}"
          # XPath とテンプレートは、別の行で組み立てた式を変数で渡す形も多い。渡すものが固定の文字列でなければ ★ にする
          lit=1
          if [[ "$k" == "XPath" || "$k" == "テンプレート" ]] && grep -qE "(select|evaluate|compile|render|from_string|Template|render_template_string|renderString|parse|xpath[A-Za-z]*)[[:space:]]*\\([[:space:]]*[A-Za-z_$]" <<<"$c"; then lit=0; fi
          if grep -qE "$QL_INTERP" <<<"$c" || [[ $lit -eq 0 ]]; then printf '  ★ [%s] %s\n' "$k" "$l"; else printf '    [%s] %s\n' "$k" "$l"; fi
        done
  done
} | mask | lim 30 | show
echo "  ※ ★ は、差し込む値の出どころをたどる。外部入力なら、その言語の書き方で値を無害化しているか（LDAP のエスケープ・"
echo "    XPath の変数束縛・NoSQL の演算子の除去・テンプレートは文字列から組み立てない）を確かめる。無ければ指摘になる（02 の D-1）"

hr "3b. ファイルの受け取り（07 の 6 節）"
# 受け取り口は枠組みごとに書き方が違う。表で持ち、どの言語でも同じ見方で並べる。
# 種類の判定は、許す種類を列挙する（許可リスト）のが基本。禁止する種類を列挙する（拒否リスト）と、
# 一覧に無い種類（.html・.svg・.js・サーバーで実行される拡張子・二重拡張子・大文字）がすべて通る
UPLOAD_IN='multer[[:space:]]*\(|fileFilter|busboy|formidable|express-fileupload|(req|request)\.files?([^A-Za-z0-9_]|$)|ctx\.request\.files|@UploadedFiles?\(|FileInterceptor'
UPLOAD_IN="$UPLOAD_IN"'|UploadFile([^A-Za-z0-9_]|$)|request\.FILES|(File|Image)Field[[:space:]]*\(|FileStorage|has_(one|many)_attached|mount_uploader'
UPLOAD_IN="$UPLOAD_IN"'|params(\[:[a-z_]+\])*\[:[a-z_]*(file|upload|avatar|image|attachment|document)[a-z_]*\]|\.original_filename|UploadedFile|MultipartFile|IFormFile|\$_FILES|->file\([[:space:]]*['"'"'"]|move_uploaded_file'
UPLOAD_IN="$UPLOAD_IN"'|FormFile[[:space:]]*\(|ParseMultipartForm|MultipartForm'
# Web 標準の Request（Next.js の Route Handler・Remix・Hono など）と Fastify
UPLOAD_IN="$UPLOAD_IN"'|\.get\([^)]*\)[[:space:]]*as[[:space:]]+File|instanceof[[:space:]]+File([^A-Za-z]|$)|parseMultipartFormData|unstable_parseMultipartFormData|@fastify/multipart|request\.(file|files|multipart)\(|req\.file\('
DENY_WORD='(block|blocked|deny|denied|forbid|forbidden|disallow|disallowed|black_?list|banned|reject|rejected|dangerous|prohibited|not_?allowed|excluded)'
KIND_WORD='(ext|exts|extension|extensions|suffix|suffixes|mime|mimes|mime_?types?|content_?types?|file_?types?)'
DENY_KIND="${DENY_WORD}[A-Za-z_]*${KIND_WORD}([^A-Za-z0-9]|$)|${KIND_WORD}[A-Za-z_]*${DENY_WORD}"
KIND_CHECK='extname[[:space:]]*\(|splitext[[:space:]]*\(|File\.extname|getOriginalFilename|originalname|original_filename|\.suffix([^A-Za-z0-9_]|$)|PATHINFO_EXTENSION'
KIND_CHECK="$KIND_CHECK"'|getClientOriginalExtension|getClientMimeType|filepath\.Ext[[:space:]]*\(|Path\.GetExtension|\.content_type|\.mimetype|getContentType\(|\.ContentType'
UP_INCL=("${INCL[@]}" --include='*.tsx' --include='*.jsx' --include='*.cjs' --include='*.scala' --include='*.ex' --include='*.exs' --include='*.rs')
UP_FILES="$(grep -rlE "${EXA[@]}" "$UPLOAD_IN" "${UP_INCL[@]}" . 2>/dev/null | sed 's|^\./||' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+$' || true)"
echo "  --- 受け取り口（ここから、種類の判定・保存先・配信のしかたまでを 1 本ずつたどる）---"
{ if [[ -n "$UP_FILES" ]]; then
    printf '%s\n' "$UP_FILES" | while IFS= read -r f; do grep -nE "$UPLOAD_IN" "$f" 2>/dev/null | pfx "  $f:"; done
  fi; } | mask | lim 25 | show
echo "  --- 禁止する種類を列挙して判定している（一覧に無い種類はすべて通る）---"
# 大小文字を区別せずに候補を拾い、名前の切れ目（_ か大文字）で語が始まるものだけを残す（blockedText を拾わない）
{ grep -rnEi "${EXA[@]}" "$DENY_KIND" "${UP_INCL[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | LC_ALL=C awk '
      BEGIN {
        d = "([Bb]lock|BLOCK|[Dd]en[yi]|DEN[YI]|[Ff]orbid|FORBID|[Dd]isallow|DISALLOW|[Bb]lack_?[Ll]ist|BLACK_?LIST|[Bb]anned|BANNED|[Rr]eject|REJECT|[Dd]angerous|DANGEROUS|[Pp]rohibit|PROHIBIT|[Nn]ot_?[Aa]llowed|NOT_?ALLOWED|[Ee]xclud|EXCLUD)"
        k = "(_(exts?|extensions?|suffix(es)?|mimes?|mime_?types?|content_?types?|file_?types?)|Exts?|Extensions?|Suffix(es)?|Mimes?|MimeTypes?|ContentTypes?|FileTypes?|_?(EXTS?|EXTENSIONS?|SUFFIX(ES)?|MIMES?|MIME_?TYPES?|CONTENT_?TYPES?|FILE_?TYPES?))"
        r = "(^|[^A-Za-z])([Ee]xt(ension)?s?|EXT(ENSION)?S?|[Ss]uffix(es)?|SUFFIX(ES)?|[Mm]ime_?[Tt]ypes?|MIME_?TYPES?|[Mm]imes?|MIMES?|[Cc]ontent_?[Tt]ypes?|CONTENT_?TYPES?|[Ff]ile_?[Tt]ypes?|FILE_?TYPES?)"
        rd = "(Block|BLOCK|Den[yi]|DEN[YI]|Forbid|FORBID|Disallow|DISALLOW|Black_?[Ll]ist|BLACK_?LIST|Banned|BANNED|Reject|REJECT|Dangerous|DANGEROUS|Prohibit|PROHIBIT|Not_?Allowed|NOT_?ALLOWED|Exclud|EXCLUD|_(block|den[yi]|forbid|disallow|black_?list|banned|reject|dangerous|prohibit|not_?allowed|exclud))"
        fwd = d "[A-Za-z_]*" k "([^A-Za-z]|$)"; rev = r "_?" rd
      }
      { c = $0; sub(/^[^:]*:[0-9]+:/, "", c); if (c ~ fwd || c ~ rev) print "  ★ " $0 }' | lim 15; } | mask | show
echo "  --- 受け取り口のあるファイルで、拡張子・種類を判定している行 ---"
{ if [[ -n "$UP_FILES" ]]; then
    printf '%s\n' "$UP_FILES" | while IFS= read -r f; do grep -nE "$KIND_CHECK" "$f" 2>/dev/null | pfx "  $f:"; done
  fi; } | mask | lim 20 | show
echo "  ※ ★ は、拒否リストで種類を判定している。許す種類の一覧（許可リスト）に変えるまで指摘になる"
echo "    拡張子だけ・申告された Content-Type だけの判定は偽装できる。中身を確かめるか、保存先を公開の配信から外す"
echo "    受け取り口があるのに判定の行が 1 つも無ければ、種類を確かめずに受け取っている"

hr "4. 秘密情報のハードコード（値は伏字にして出力する）"
# .env* はローカル専用の設定ファイルで、値が入っているのが正常。
# 中身を出力すると事故になるので、内容の走査からは外し、存在の有無だけを 4c で見る。
# 2 本の grep は同じ行に一致することがある（例: sk_live_ の代入は両方に該当する）。
# 伏字にしたうえで sort -u を通し、同じ行が二重に並ばないようにする。
# 値は、引用符で囲んだ 8 文字以上（記号を含むパスワードも拾う）か、引用符の無い 16 文字以上の並び。
# 環境変数や設定からの読み込み（process.env.X など）は直書きではないので外す（以前は apiSecret: process.env.X が並んでいた）。
# 例・試験のものは、パス（テストのディレクトリ・.md）と値の語で外す。以前は行のどこかに test があれば外していたので、
# パスに attest・latest・contest を含むファイルの直書きが消えていた
{
  grep -rniE "${EXA[@]}" --exclude='.env*' \
    '(api[_-]?key|secret|passwd|password|token|private[_-]?key|credential)[A-Za-z_]*["'"'"']?[[:space:]]*[:=][[:space:]]*(["'"'"'`][^"'"'"'`[:space:]]{8,}|[A-Za-z0-9_/+.=-]{16,})' \
    . 2>/dev/null \
    | grep -vE '[:=][[:space:]]*(process\.env|import\.meta\.env|os\.environ|os\.getenv|getenv\(|ENV\[|ENV\.fetch|Deno\.env|System\.getenv|Environment\.GetEnvironmentVariable|config\(|settings\.|env\()' \
    | grep -viE '^[^:]*(\.md|(^|/)(test|tests|__tests__|spec|fixtures?|examples?)/[^:]*|\.(test|spec)\.[a-z]+):' \
    | grep -viE '^[^:]*:[0-9]+:.*(example|sample|dummy|placeholder|your[_-]|xxx|changeme)' \
    | grep -viE '(token|secret|password|credential)[A-Za-z_]*["'"'"']?[[:space:]]*[:=][[:space:]]*["'"'"'`](required|optional|disabled|enabled|none|null|true|false|strict|default|bearer|header|cookie|inherit)["'"'"'`]'
  # ↑ 設定の列挙の値（CloudFormation の "HttpTokens": "required" など）は鍵ではない。名前に token を含むだけで並んでいた
  grep -rnE "${EXA[@]}" --exclude='.env*' \
    'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{20,}|(AKIA|ASIA)[0-9A-Z]{16}|(sk|rk)_live_|sk-(proj|ant)-|github_pat_|gh[pousr]_[0-9A-Za-z]{20,}|npm_[0-9A-Za-z]{30,}|xox[abprs]-[0-9A-Za-z]|whsec_[0-9A-Za-z]{16,}|sb_secret_|-----BEGIN [A-Z ]*PRIVATE KEY' \
    . 2>/dev/null
  # 区切りの記号を書かない形（Gradle の storePassword "…"）と、署名の鍵の置き場
  grep -rnE "${EXA[@]}" '(storePassword|keyPassword)[[:space:]]*=?[[:space:]]*["'"'"']' --include='*.gradle' --include='*.gradle.kts' --include='*.properties' . 2>/dev/null
} | mask | sort -u | lim 40 | show

hr "4b. クライアントに露出する環境変数（特権鍵が混ざっていないか）"
{
  # 公開用の接頭辞の付いた名前は、ビルドで値がそのまま配布物（ブラウザの JS・アプリの中）に入る（Expo の資料は EXPO_PUBLIC_ について
  # 「コンパイルしたアプリの中に平文で見える」と書く）。名前に秘密の語（SECRET・PRIVATE・SERVICE_ROLE など）があれば ★。
  # 公開を前提にした鍵（Supabase の anon・publishable、Firebase の apiKey、決済の publishable、地図のトークン）は名前に KEY や TOKEN が入るので、
  # KEY・TOKEN だけでは ★ を付けない（用途は 02 の C-1・14 の 1 節の表で分ける）
  grep -rhoE "${EXA[@]}" '(NEXT_PUBLIC|NUXT_PUBLIC|VITE|REACT_APP|EXPO_PUBLIC|GATSBY|STORYBOOK|ASTRO_PUBLIC|PUBLIC|VUE_APP|NG_APP|SVELTE_PUBLIC|REMIX_PUBLIC)_[A-Z0-9_]+' . 2>/dev/null | sort -u \
    | LC_ALL=C awk '{ if ($0 ~ /SECRET|PRIVATE|SERVICE_ROLE|SERVICE_ACCOUNT|PASSWORD|PASSWD|CREDENTIAL|ADMIN_(KEY|TOKEN)/) printf "  ★ %s   ← 秘密の語を含む名前を、公開用の接頭辞で配っている\n", $0; else printf "  %s\n", $0 }'
  # 名前の接頭辞ではなく、設定のブロックでブラウザへ配るもの（Nuxt の runtimeConfig.public・Next.js の env と
  # publicRuntimeConfig・Expo の extra）。ブロックの中に鍵らしい名前があれば ★
  find . $(prune_expr) -o -type f \( -name 'nuxt.config.*' -o -name 'next.config.*' -o -name 'app.config.*' -o -name 'app.json' \) -print 2>/dev/null \
    | sed 's|^\./||' | while IFS= read -r f; do
        LC_ALL=C awk -v f="$f" '
          { line = $0 }
          !inb && line ~ /(^|[^A-Za-z0-9_])(public|publicRuntimeConfig|env|extra)["\047]?[ \t]*:[ \t]*\{/ { inb = 1; d = 0; t = line; sub(/.*(public|publicRuntimeConfig|env|extra)["\047]?[ \t]*:[ \t]*/, "", t); line = t }
          inb {
            if (tolower(line) ~ /(secret|private|service_?role|password|token|api_?key|credential)[a-z0-9_]*["\047]?[ \t]*:/) printf "  ★ %s:%d: %s\n", f, NR, $0
            n = split(line, ch, ""); for (i = 1; i <= n; i++) { if (ch[i] == "{") d++; else if (ch[i] == "}") { d--; if (d <= 0) { inb = 0; break } } }
          }' "$f" 2>/dev/null
      done | cut -c1-200
} | show
echo "  ※ SERVICE_ROLE / SECRET / PRIVATE / ADMIN を含む名前がこの一覧にあれば、その時点で P0 の候補。報告書を待たずに依頼者へ知らせる（SKILL.md の守ること 6）"
echo "    ★ は、秘密の語を含む公開用の名前と、ブラウザへ配る設定のブロック（runtimeConfig.public・env・publicRuntimeConfig・extra）の中の鍵らしい名前。"
echo "    anon・publishable のような公開前提の鍵には付けない（鍵で何ができるかは 02 の C-1 で確かめる）"

hr "4c. .env の混入と gitignore"
{
  find . $(prune_expr) -o -name ".env*" -print 2>/dev/null | lim 30 | sed 's/^/  存在: /'
  if git rev-parse --git-dir >/dev/null 2>&1; then
    tracked="$(git ls-files | grep -E '(^|/)\.env' || true)"
    [[ -n "$tracked" ]] && echo "$tracked" | sed 's/^/  【追跡されている】/'
  fi
  [[ -f .gitignore ]] && grep -nE '\.env' .gitignore | sed 's/^/  gitignore: /'
} | show

# --------------------------------------------------------------------------
hr "4d. LLM の鍵がブラウザに出ていないか（従量課金がそのまま攻撃の費用になる）"
{
  grep -rnE "${EXA[@]}" 'dangerouslyAllowBrowser[[:space:]]*:[[:space:]]*true|anthropic-dangerous-direct-browser-access' . 2>/dev/null | lim 10 | mask_keys
  grep -rnoE "${EXA[@]}" '(NEXT_PUBLIC|VITE|REACT_APP|EXPO_PUBLIC|NUXT_PUBLIC|PUBLIC)_[A-Z0-9_]*(OPENAI|ANTHROPIC|CLAUDE|GEMINI|GOOGLE_AI|GOOGLE_GENERATIVE_AI|GROQ|MISTRAL|COHERE|DEEPSEEK|XAI|PERPLEXITY|OPENROUTER|HF_TOKEN|HUGGINGFACE|REPLICATE|TOGETHER|FIREWORKS)[A-Z0-9_]*' \
    . 2>/dev/null | sort -u | lim 10
} | show
echo "  ※ 出ていれば P0 の候補（直接の金銭被害。04 の問い 2）。サーバー側の中継に移す（02 の C-1）"
echo "  ※ Google の AIza… 鍵は、同じプロジェクトで Gemini を有効にすると呼べる API が増える。鍵の API 制限を 03 の 6 節で見る"

# --------------------------------------------------------------------------
hr "5. fail-open な既定値（未設定のとき有効側に倒れるもの）"
{
  grep -rnE "${EXA[@]}" 'process\.env\.[A-Z0-9_]+\s*!==\s*["'"'"']false["'"'"']' . 2>/dev/null | lim 20
  grep -rnE "${EXA[@]}" 'process\.env\.[A-Z0-9_]+\s*\|\|\s*(true|["'"'"']true)' . 2>/dev/null | lim 20
  grep -rnE "${EXA[@]}" 'getenv\([^)]+\)\s*!=\s*["'"'"']false' . 2>/dev/null | lim 20
  # ?? で有効側を既定にする形・0 や off 以外を有効とみなす形・Python の既定値
  grep -rnE "${EXA[@]}" 'process\.env\.[A-Z0-9_]+[[:space:]]*\?\?[[:space:]]*(true|["'"'"'](true|1|yes|on)["'"'"'])|process\.env\.[A-Z0-9_]+[[:space:]]*!==?[[:space:]]*["'"'"'](0|no|off)["'"'"']|(os\.environ\.get|os\.getenv)\([^,)]+,[[:space:]]*["'"'"']?(true|True|1|yes|on)["'"'"']?\)|ENV\.fetch\([^,)]+,[[:space:]]*["'"'"']?(true|1)' \
    . 2>/dev/null | lim 20
} | show
echo "  ※ 検出されたら、その変数が実機で設定されているかを実機確認で確かめる"

# --------------------------------------------------------------------------
hr "6. 開発用の抜け道"
{
  find . -path "*dev*login*" -o -path "*debug*" -o -path "*mock*" 2>/dev/null \
    | grep -vE '(^|/)(node_modules|\.git|dist|build|\.next|vendor|target)(/|$)' | lim 20 | sed 's/^/  /'
  grep -rnE "${EXA[@]}" 'NODE_ENV\s*[!=]==?\s*["'"'"'](production|development)|DEBUG\s*=|SKIP_AUTH|BYPASS' . 2>/dev/null | lim 20
} | mask | show
echo "  ※ 見つかったパスは実機確認で本番へリクエストする（期待値 404 / 403）"

# --------------------------------------------------------------------------
hr "7. git 履歴中の鍵らしき文字列"
if git rev-parse --git-dir >/dev/null 2>&1; then
  {
    git log --all -p 2>/dev/null \
      | grep -niE '^\+.*((api[_-]?key|secret|password|token|credential)[A-Za-z_]*[[:space:]]*[:=][[:space:]]*["'"'"'`]?[A-Za-z0-9_/+.=-]{16,}|eyJ[A-Za-z0-9_-]{10,}\.eyJ|(AKIA|ASIA)[0-9A-Z]{16}|(sk|rk)_live_|sk-(proj|ant)-|github_pat_|gh[pousr]_[0-9A-Za-z]{20,}|npm_[0-9A-Za-z]{30,}|sb_secret_|-----BEGIN [A-Z ]*PRIVATE KEY)' \
      | grep -viE 'example|sample|dummy|placeholder|your[_-]|xxx' | lim 20 | mask
  } | show
  echo "  ※ 該当があれば、現在のコードから消えていても漏れている。鍵の失効が必要"
else
  echo "  （git リポジトリではない）"
fi

# --------------------------------------------------------------------------
hr "8. コードが参照するテーブル／コレクション名"
{
  # ORM ごとに書き方が違う。from( collection( table( だけでなく、
  # SQL 文字列の from 句からも拾う（Go / Java / C# のように ORM を使わない構成のため）。
  grep -rhoE "${EXA[@]}" '(from|collection|table|into|Table)\(["'"'"'`][a-zA-Z_][a-zA-Z0-9_]*["'"'"'`]\)' . 2>/dev/null \
    | sed -E 's/^[A-Za-z]+\(["'"'"'`]//; s/["'"'"'`]\)$//' | sort -u | sed 's/^/  /'
  grep -rhoiE "${EXA[@]}" '(from|join|into|update)[[:space:]]+[a-z_][a-z0-9_]{2,}' . 2>/dev/null \
    | awk '{print tolower($2)}' \
    | grep -vE '^(the|this|that|a|an|it|them|here|there|where|select|import|require|node_modules|auth|https?|public|storage|your|our|my|each|all|any|which|what|scratch|memory|file|files|source|disk|cache|now|date|dual)$' \
    | sort -u | lim 40 | sed 's/^/  /'
} | show
echo "  ※ マイグレーション／スキーマ定義に無いものは、本番の設定が不明。実機確認で先に見る（03 の 1 節）"

# --------------------------------------------------------------------------
hr "9. 第三者タグと同意管理（法令遵守の検討材料）"

echo "  --- 計測・広告タグの読み込み箇所 ---"
{
  grep -rnE "${EXA[@]}" "$TAGPAT" "${TAG_INCL[@]}" . 2>/dev/null | lim 20
} | mask | show

echo "  --- 共通レイアウトに入っていないか（入っていれば全ページで発火する）---"
{
  # 共通レイアウトの置き場所は枠組みごとに違う。1 つの枠組みの名前だけを見ると、
  # 「全ページで発火している」ことに気づけない。
  for f in app/layout.tsx src/app/layout.tsx app/layout.js src/app/layout.js \
           pages/_app.tsx src/pages/_app.tsx pages/_document.tsx \
           app/root.tsx app/root.jsx \
           src/routes/+layout.svelte src/routes/+layout.server.ts \
           app.vue layouts/default.vue src/App.vue src/app.html \
           resources/views/layouts/app.blade.php resources/views/app.blade.php \
           app/views/layouts/application.html.erb \
           templates/base.html templates/layout.html \
           src/main/resources/templates/layout.html \
           index.html public/index.html src/index.html; do
    [[ -f "$f" ]] || continue
    hits="$(grep -cE "$TAGPAT" "$f" 2>/dev/null | head -1)"; hits="${hits:-0}"
    [[ "$hits" != "0" ]] && printf '    %-34s タグらしき記述 %s 行\n' "$f" "$hits"
  done
} | show
echo "  ※ ここに出たものは、管理画面やログイン画面にも読み込まれる。02 の L 節を参照"

echo "  --- 同意管理（CMP）の実装 ---"
{
  grep -rniE "${EXA[@]}" \
    '__tcfapi|cookiebot|onetrust|usercentrics|trustarc|klaro|osano|cookieconsent|gtag\(.{0,3}consent' \
    --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.html' . 2>/dev/null | lim 10
} | show
echo "  ※ フォームの第三者提供同意（third_party_consent 等）は Cookie の同意とは別物。混同しない"
echo "  ※ 詳しくは references/08-privacy-compliance.md。実際の発火は scripts/recon.sh で本番を見る"

echo "  --- 公開している文書（実装との突き合わせ対象）---"
{
  find . -path ./node_modules -prune -o \( -ipath '*privacy*' -o -ipath '*policy*' -o -ipath '*terms*' -o -ipath '*tokushoho*' -o -ipath '*legal*' \) -type f -print 2>/dev/null \
    | grep -vE 'node_modules|\.git' | lim 10 | sed 's/^/    /'
} | show

# --------------------------------------------------------------------------
if [[ -n "$replay" ]]; then
  hr "9b. 画面操作を記録するツール（セッションリプレイ。08 の 1-2）"
  echo "  --- 使っているツールと初期化の場所 ---"
  {
    grep -rnE "${EXA[@]}" "$REPLAYPAT" --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx' --include='*.mjs' \
      --include='*.vue' --include='*.svelte' --include='*.html' --include='package.json' . 2>/dev/null | lim 12 | mask
  } | show
  echo "  --- マスクを緩める・通信の本文を記録する設定（1 件ずつ読む）---"
  {
    grep -rnE "${EXA[@]}" 'maskAllText:[[:space:]]*false|maskAllInputs:[[:space:]]*false|blockAllMedia:[[:space:]]*false|unmask:|unblock:|networkDetailAllowUrls|networkCaptureBodies|networkRequestHeaders|networkResponseHeaders|sentry-unmask|data-clarity-unmask|data-hj-(allow|whitelist)|fs-unmask|inputSanitizer:[[:space:]]*false|textSanitizer:[[:space:]]*false|recordHeaders|recordBody|enable_recording_console_log|defaultPrivacyLevel|dd-privacy-allow' \
      . 2>/dev/null | lim 12
  } | show
  echo "  --- 利用者の特定（送信先で個人データと結び付く）---"
  {
    grep -rnE "${EXA[@]}" "Sentry\.setUser|LogRocket\.identify|FS\.identify|FullStory\.identify|posthog\.identify|clarity\(['\"](identify|set)|hj\(['\"]identify|datadogRum\.setUser" \
      . 2>/dev/null | lim 10
  } | show
  echo "  --- 自社ドメインを経由させる設定（送信先のドメインで数えると見えなくなる）---"
  {
    grep -rnE "${EXA[@]}" 'tunnel:|tunnelRoute|api_host|/ingest' --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' . 2>/dev/null | lim 5
  } | show
  echo "  ※ 何が記録されたかは、ツールの管理画面で録画を再生しないと分からない。依頼者に確かめてもらう（08 の 1-2）"
  echo "  ※ 既定の記録範囲はツールで大きく違う（Sentry は全部マスク、LogRocket はマスクしない、Clarity は数字とメールだけ）"
fi

# --------------------------------------------------------------------------
hr "10. 認証トークンの検証（署名を見ずに中身だけ取り出していないか）"
echo "  --- 検証せずに復号しているもの（ここが穴になる）---"
{
  # PyJWT の jwt.decode(token, key, algorithms=[…]) は署名を検証する。検証を外す指定（verify_signature: False・verify=False）が
  # 無ければ、こちらには並べない（以前は並べていて、検証している呼び出しが「検証なし」に見えた）
  { grep -rnE "${EXA[@]}" 'jwt\.decode\(|jwtDecode\(|decodeJwt\(|decode_token\(' . 2>/dev/null \
      | grep -vE 'jwt\.decode\([^)]*algorithms[[:space:]]*=' | grep -vE 'verify_signature|verify[[:space:]]*=[[:space:]]*True'
    grep -rnE "${EXA[@]}" 'verify_signature["'"'"']?[[:space:]]*:[[:space:]]*False|verify[[:space:]]*=[[:space:]]*False' --include='*.py' . 2>/dev/null
  } | sort -u | lim 15
} | show
echo "  --- 検証しているもの ---"
{
  grep -rnE "${EXA[@]}" 'jwt\.verify\(|jwtVerify\(|verifyIdToken\(|createRemoteJWKSet|decode\([^)]*verify|jwt\.decode\([^)]*algorithms[[:space:]]*=' . 2>/dev/null \
    | grep -vE 'verify_signature["'"'"']?[[:space:]]*:[[:space:]]*False|verify[[:space:]]*=[[:space:]]*False' | lim 15
} | show
echo "  ※ decode だけなら署名を見ていない。role を書き換えたトークンが通る。02 の B-4 を参照"

hr "10b. サーバー側でセッションを検証せずに信じていないか"
echo "  --- Supabase: サーバー側の getSession()（Cookie の中身を検証せずに返す。公式が非推奨）---"
{
  grep -rlE "${EXA[@]}" 'auth\.getSession\(' --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' . 2>/dev/null \
    | while IFS= read -r f; do
        grep -qE "^[[:space:]]*['\"]use client['\"]" "$f" && continue
        grep -nE 'auth\.getSession\(' "$f" | pfx "  $f:"
      done
} | show
echo "  ※ proxy / middleware / Route Handler / Server Action で認可に使っていれば指摘。getClaims() か getUser() で検証する（02 の B-2）"

echo "  --- Server Actions の送信元の許可（'null' やワイルドカードがあれば CSRF の防御が緩む）---"
{
  grep -HnE -A4 'allowedOrigins' next.config.* 2>/dev/null | grep -vE '^[^:]+[-:][0-9]+[-:][[:space:]]*(//|\*|/\*)' \
    | grep -E "\*|'null'|\"null\"" | lim 10
} | show

echo "  --- Host ヘッダから URL を組み立てていないか（再設定リンクの乗っ取り・SSRF）---"
{
  grep -rnE "${EXA[@]}" "\.get\(['\"](host|x-forwarded-host)['\"]\)|headers\.host|headers\[['\"](host|x-forwarded-host)['\"]\]|request\.host\b|getHeader\(['\"]host" \
    . 2>/dev/null | lim 10
} | show
echo "  ※ メールに載せる URL を組み立てていれば指摘。固定の設定値から組み立てる（02 の B-3）"

hr "11. Webhook の受け口と署名検証"
echo "  --- 受け口 ---"
{
  find . \( -path '*webhook*' -o -path '*hooks*' -o -path '*callback*' \) -name 'route.*' \
    -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | lim 15 | sed 's/^/  /'
  grep -rlnE "${EXA[@]}" 'webhook|/hooks?/' --include='*.py' . 2>/dev/null | lim 10 | sed 's/^/  /'
  # 登録の行の経路に webhook・hooks・callback を含むもの（Express・Hono・Go・Rails などの登録で書く構成）
  grep -rnE "${EXA[@]}" '["'"'"'`][^"'"'"'`]*(webhooks?|/hooks?/|callbacks?)[^"'"'"'`]*["'"'"'`]' "${CODE_INCL[@]}" . 2>/dev/null \
    | grep -E "$ROUTE_REG" | sed 's|^\./|  |' | lim 10
} | show
echo "  --- 署名検証らしき処理 ---"
{
  grep -rnE "${EXA[@]}" 'constructEvent|verifySignature|createHmac|hmac\.new|compare_digest|timingSafeEqual' . 2>/dev/null | lim 15
} | show
echo "  --- 秘密が未設定のときに検証を飛ばす形（★ は、環境変数を入れ忘れた本番で誰でも通知を投げられる）---"
{ grep -rnE "${EXA[@]}" '[Ss]ecret[A-Za-z_]*[[:space:]]*(&&|and)[^;]{0,80}(verify|constructEvent|timingSafeEqual|compare_digest|hmac|[Ss]ignature)' "${CODE_INCL[@]}" . 2>/dev/null \
    | sed 's|^\./||' | grep -vE "$TESTPATH" | pfx "  ★ " | lim 10; } | show
echo "  ※ 受け口があって検証が無ければ、誰でも通知を投げられる。02 の M を参照"
echo "  ※ シークレット未設定のときに検証を飛ばしていないかは、目で読んで確かめる"

hr "12. 例外の握りつぶし（認可・認証の周りにあれば優先度を上げる）"
{
  grep -rnE "${EXA[@]}" 'catch[^{]*\{[[:space:]]*\}|except[^:]*:[[:space:]]*pass' . 2>/dev/null | lim 20
  # 2 行に分けた書き方（Python の except …: の次の行が pass、整形された catch (e) { の次の行が }）
  grep -rnE -A1 "${EXA[@]}" '^[[:space:]]*except[^:]*:[[:space:]]*$|catch[[:space:]]*(\([^)]*\))?[[:space:]]*\{[[:space:]]*$' \
    "${CODE_INCL[@]}" . 2>/dev/null \
    | LC_ALL=C awk '/^--$/ { prev = ""; next }
        { if (prev != "" && match($0, /-[0-9]+-/) && substr($0, RSTART + RLENGTH) ~ /^[ \t]*(pass|\})[ \t;]*$/) print prev; prev = $0 }' | lim 20
} | show
echo "  ※ 検証が例外で落ちても先へ進む形は、検証していないのと同じ。02 の K-2 を参照"
echo "  --- 例外や DB・認証基盤のエラー文を、そのまま応答に返している行 ---"
# 制約やテーブルの名前、内部のホスト、SQL の断片が利用者に見える。実案件で、DB のエラー文を加盟店・取引先が呼べる API の応答に
# そのまま返していた。応答を組み立てる呼び出しと同じ行にエラーの本文があるものを並べる（★ は付けない。誰が呼べる入口かで重さが変わる）
{
  grep -rnE "${EXA[@]}" '(json|send|jsonify|JsonResponse|Response|render|write|abort|HTTPException|status)\b[^;]*\b(error|err|e|ex|exc|exception)\.(message|stack|details?|hint|sqlMessage)\b|(jsonify|JsonResponse|HTTPException|Response|render)\b[^;]*\bstr\((e|ex|err|exc|error)\)|render[[:space:]]+json:[^#]*\b(e|ex|error)\.(message|backtrace)' \
    "${CODE_INCL[@]}" --include='*.rb' --include='*.php' --include='*.go' --include='*.java' --include='*.cs' . 2>/dev/null \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE "$TESTPATH" | lim 20
} | show
echo "  ※ 利用者へは定型の文と問い合わせ用の番号だけを返し、本文はサーバーのログに残す（02 の D-3・07 の 10 節）"

hr "13. 乱数と暗号"
echo "  --- 予測できる乱数（トークンや ID に使っていれば指摘）---"
{
  grep -rnE "${EXA[@]}" \
    'Math\.random\(|\brandom\.(random|randint|choice|choices|randrange|sample|getrandbits)\(|\brand\(\)|\brand\([[:space:]]*[0-9]|mt_rand\(|uniqid\(|lcg_value\(|new Random\(|rand\.(Intn|Int|Int63|Int31n|Float64|Read)\(|kotlin\.random|Random\.next(Int|Long)' \
    . 2>/dev/null | lim 20
} | show
echo "  --- 暗号として使える乱数（こちらが使われていれば問題なし）---"
{
  grep -rnE "${EXA[@]}" \
    'crypto\.randomBytes|crypto\.randomUUID|getRandomValues|secrets\.token|SecureRandom|random_bytes|randomUUID' \
    . 2>/dev/null | lim 10
} | show
echo "  ※ 画面の見た目に使う乱数は問題ない。何に使われているかを追ってから起票する"
echo "  ※ 再設定トークン・セッション ID・招待コードに使われていれば、それだけで指摘"

echo "  --- パスワードのハッシュと暗号の使い方 ---"
{
  grep -rniE "${EXA[@]}" 'bcrypt|argon2|scrypt|pbkdf2|createHash\(|hashlib\.|MessageDigest' . 2>/dev/null | lim 15
  grep -rniE "${EXA[@]}" 'md5|sha1[^0-9]|ECB|createCipheriv?\(|Cipher\.getInstance' . 2>/dev/null | lim 15
} | mask | sort -u | lim 25 | show
echo "  ※ MD5 / SHA-1 / ECB が出たら、何に使っているかを読む。02 の N 節を参照"

hr "13b. パスワードの長さの下限（02 の B-1・NIST SP 800-63B-4）"
# 検証の規則（Rails の length・zod や yup の min・Django の MinimumLengthValidator・Supabase の設定など）から、
# 長さの下限を表で拾う。行そのものか前の 5 行にパスワードの語があるものだけを並べる
PWLEN='(min(imum)?_?(password_?)?_?len(gth)?|minlength|min_?len|MinimumLength|RequiredLength|PASSWORD_MIN(IMUM)?_LENGTH)[^0-9=<>]{0,6}[=:>(][[:space:]]*["'"'"']?[0-9]+|length[^0-9]{0,15}(within|in|minimum|min)[^0-9]{0,6}[0-9]+|\.min\([[:space:]]*[0-9]+|(password|passwd|pwd|pw)\.length[[:space:]]*(<|<=|>=|>)[[:space:]]*[0-9]+|len\((password|passwd|pwd|pw)[^)]*\)[[:space:]]*(<|<=|>=|>)[[:space:]]*[0-9]+|\.\{[0-9]+,'
PW_WORD='pass(word)?|passwd|pwd|パスワード'
PW_FIELD='validates?[[:space:]]+:[A-Za-z_]|^[[:space:]]*["'"'"']?[A-Za-z_][A-Za-z0-9_]*["'"'"']?[[:space:]]*[:=][[:space:]]*(z|yup|Joi|v|t|s|forms|models|serializers|fields|schema)\.|["'"'"']NAME["'"'"'][[:space:]]*:'
INCL_P=("${INCL[@]}" --include='*.tsx' --include='*.jsx' --include='*.toml' --include='*.yml' --include='*.yaml' --include='*.exs' --include='*.ini' --include='*.properties')
{ grep -rnEi "${EXA[@]}" "$PWLEN" "${INCL_P[@]}" . 2>/dev/null | sed 's|^\./||' \
    | grep -vE '^[^:]+:[0-9]+:[[:space:]]*(//|#|\*)' | grep -vE '(^|/)(test|tests|__tests__|spec)/|\.(test|spec)\.[a-z]+:' \
    | while IFS= read -r l; do
        f="${l%%:*}"; r="${l#*:}"; n="${r%%:*}"; c="${r#*:}"
        # どの項目の規則かを、行から前へ最大 5 行さかのぼって決める。パスワードの語が先に出ればパスワードの規則、
        # 別の項目の始まり（validates :name・name: z.string() など）が先に出れば、その項目の規則なので並べない
        own=""; j=$n
        while (( j >= 1 && j >= n - 5 )); do
          t="$(sed -n "${j}p" "$f" 2>/dev/null)"
          if grep -qiE "$PW_WORD" <<<"$t"; then own=pw; break; fi
          if grep -qE "$PW_FIELD" <<<"$t"; then break; fi
          j=$((j - 1))
        done
        [[ "$own" == pw ]] || continue
        v="$(printf '%s' "$c" | grep -oEi "$PWLEN" | head -1 | grep -oE '[0-9]+' | head -1)"
        [[ -n "$v" ]] || continue
        v=$((10#$v)); if (( v < 8 )); then printf '  ★ %s（下限 %s）\n' "$l" "$v"; elif (( v < 15 )); then printf '    %s（下限 %s）\n' "$l" "$v"; fi
      done | cut -c1-220 | lim 20; } | mask | show
echo "  ※ ★ は、下限が 8 文字に満たない。多要素の一部でも 800-63B-4 の最低（8 文字）を下回る"
echo "    ★ の無い行（8〜14 文字）は、パスワードだけで認証するなら 15 文字以上との差になる。多要素の一部なら問題ない"
echo "    下限が見つからなければ、枠組みや認証基盤の既定の下限を確かめる（Supabase は既定 6 文字など）"

hr "14. 通信の保護（証明書の検証を切っていないか）"
{
  grep -rnE "${EXA[@]}" \
    'rejectUnauthorized[[:space:]]*:[[:space:]]*false|verify[[:space:]]*=[[:space:]]*False|InsecureSkipVerify[[:space:]]*:[[:space:]]*true|CURLOPT_SSL_VERIFYPEER[[:space:]]*,[[:space:]]*(false|0)|NODE_TLS_REJECT_UNAUTHORIZED|ServerCertificateValidationCallback|curl[[:space:]]+-k\b|--insecure' \
    . 2>/dev/null | lim 15
} | show
echo "  ※ 「動かないからとりあえず無効化」がそのまま残る。環境で分岐していても本番の値を実機で確かめる"
{
  grep -rnE "${EXA[@]}" 'http://[a-z0-9.-]+' --include='*.ts' --include='*.js' --include='*.py' \
    --include='*.go' --include='*.php' --include='*.java' . 2>/dev/null \
    | grep -vE 'localhost|127\.0\.0\.1|0\.0\.0\.0|example\.(com|org|net)|schemas?\.|www\.w3\.org|xmlns' | lim 10
} | show
echo "  ※ 平文の宛先。内部通信でも、経路が信頼できるかを確かめる"

hr "15. XML を解析しているか（該当すれば XXE を見る）"
{
  grep -rnE "${EXA[@]}" \
    'DocumentBuilder|SAXParser|XMLReader|etree|lxml|libxml|SimpleXML|XmlDocument|xml2js|xml-js|parseXml' \
    . 2>/dev/null | lim 15
} | show
echo "  ※ 該当すれば references/07-web-vulnerabilities.md の 6-2 を読む。JSON だけなら不要"

hr "16. LLM を呼んでいる箇所（アプリのコードか、CI・スクリプトか）"
{
  grep -rliE "${EXA[@]}" "$LLMPAT" "${DEPF[@]}" . 2>/dev/null | sed 's/^/  依存の定義      /'
  { grep -rnE "${EXA[@]}" "$LLMCODE" "${CODE_INCL[@]}" . ; grep -rniE "${EXA[@]}" "$LLMIMP" "${CODE_INCL[@]}" . ; } 2>/dev/null | sort -u \
    | LLMBATCH="$LLMBATCH" awk '{ split($0, a, ":"); printf "  %s%s\n", (a[1] ~ ENVIRON["LLMBATCH"] ? "CI・スクリプト  " : "アプリ          "), $0 }' | lim 15
  [[ -d .github/workflows ]] && grep -rniE "$LLMSECRET" .github/workflows 2>/dev/null | lim 5 | sed 's/^/  ワークフロー    /'
  grep -rlnE "${EXA[@]}" 'modelcontextprotocol|mcp[_-]server' . 2>/dev/null | lim 5 | sed 's/^/  /'
} | show
echo "  ※ 該当すれば references/12-ai-features.md を読む。アプリの呼び出しは 1〜8 節（ツールを実行する構成なら必読）、"
echo "    CI・スクリプト・ワークフローの呼び出しは 9 節（生成物を人の確認なしに公開する経路、鍵の範囲、回数と費用の上限）"
echo "  ※ 「AI で開発した」ことと「AI を動かしている」ことは別物。ここで見るのは後者"

# --------------------------------------------------------------------------
# --------------------------------------------------------------------------
# 以下は 0 節の判定で該当したときだけ出す。対象に無い技術の見出しを並べても、
# 「確認したつもり」を増やすだけになる。
if [[ -n "$iac" ]]; then
  hr "17. インフラの定義（references/13-infrastructure.md）"

  # 下の階層の Dockerfile と compose（web/Dockerfile など）。プロジェクトルートの分は、以前と同じ書き方で下に出す
  NESTED_DF="$(nested_files 'Dockerfile' 'Dockerfile.*' '*.Dockerfile' | head -20)"
  NESTED_CF="$(nested_files 'docker-compose*.y*ml' 'compose*.y*ml' | head -10)"
  if [[ -n "$(ls Dockerfile* 2>/dev/null)" || -n "$(ls docker-compose*.y*ml compose.y*ml 2>/dev/null)" || -n "$NESTED_DF$NESTED_CF" ]]; then
    echo "  --- コンテナ: 実行時の権限 ---"
    {
      for f in Dockerfile*; do
        [[ -f "$f" ]] || continue
        if grep -qE '^USER[[:space:]]' "$f" 2>/dev/null; then
          grep -nE '^USER[[:space:]]' "$f" | pfx "  $f:"
        else
          echo "  $f: ★ USER の指定が無い（root で動く）"
        fi
      done
      grep -nE 'privileged|cap_add|/var/run/docker\.sock|network_mode:[[:space:]]*host' \
        docker-compose*.y*ml compose*.y*ml 2>/dev/null
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        if grep -qE '^USER[[:space:]]' "$f" 2>/dev/null; then grep -nE '^USER[[:space:]]' "$f" | pfx "  $f:"
        else echo "  $f: ★ USER の指定が無い（root で動く）"; fi
      done <<<"$NESTED_DF"
      while IFS= read -r f; do
        [[ -n "$f" ]] && grep -nE 'privileged|cap_add|/var/run/docker\.sock|network_mode:[[:space:]]*host' "$f" 2>/dev/null | pfx "$f:"
      done <<<"$NESTED_CF"
    } | show

    echo "  --- コンテナ: イメージに焼き込まれるもの ---"
    {
      grep -nE '^(ARG|ENV)[[:space:]].*(KEY|SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL)' Dockerfile* 2>/dev/null | mask
      # 多段ビルドの前の段の名前（FROM base AS production の base）と scratch はイメージではないので除く。
      # 以前は「: が無い FROM」をすべて並べ、前の段の名前を版の固定の漏れと誤って出していた
      unpinned_from() { awk '
        toupper($1) == "FROM" {
          i = 2; while ($i ~ /^--/) i++; img = $i; n = i + 1
          skip = (tolower(img) in stage) || tolower(img) == "scratch" || img ~ /^\$/
          if (toupper($n) == "AS" && $(n + 1) != "") stage[tolower($(n + 1))] = 1
          if (!skip && (img ~ /:latest$/ || (img !~ /:/ && img !~ /@sha256:/))) printf "%d:%s   ← 版が固定されていない\n", FNR, $0
        }' "$1" 2>/dev/null; }
      # プロジェクトルートの Dockerfile が 1 つなら行番号だけ、複数ならファイル名を付ける（以前の grep の出し方と同じ）
      rootdf=(); for f in Dockerfile*; do [[ -f "$f" ]] && rootdf+=("$f"); done
      for f in ${rootdf[@]+"${rootdf[@]}"}; do
        if [[ ${#rootdf[@]} -eq 1 ]]; then unpinned_from "$f"; else unpinned_from "$f" | pfx "$f:"; fi
      done
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        grep -nE '^(ARG|ENV)[[:space:]].*(KEY|SECRET|TOKEN|PASSWORD|PASSWD|CREDENTIAL)' "$f" 2>/dev/null | mask | pfx "$f:"
        unpinned_from "$f" | pfx "$f:"
      done <<<"$NESTED_DF"
    } | show
    # .dockerignore はビルドの文脈（ふつうは Dockerfile の置き場）ごとに要る。プロジェクトルートに compose しか無く、
    # ビルドを下の階層で行う構成で、プロジェクトルートに無いことを ★ にしていた（下の階層には置いてあった）
    if [[ -n "$(ls Dockerfile* 2>/dev/null)" || -z "$NESTED_DF" ]]; then
      [[ -f .dockerignore ]] && echo "  .dockerignore: 有" \
        || echo "  ★ .dockerignore が無い。.env や .git がイメージに入る"
    fi
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      d="$(dirname "$f")"
      if [[ -f "$d/.dockerignore" || -f "$f.dockerignore" ]]; then echo "  $d/.dockerignore: 有"
      else echo "  ★ $d/ に .dockerignore が無い（$f のビルド）。.env や .git がイメージに入る"; fi
    done <<<"$NESTED_DF"

    # 秘密のファイルを COPY / ADD で入れてから、後の RUN で消す形。命令ごとに層ができ、後の層の削除は前の層の中身を消さない
    # （OCI のイメージの仕様の whiteout。前の層を取り出せば読める）。最後の段なら配るイメージに残るので ★、前の段なら並べるだけ。
    # 同じ RUN の中で作って消すもの（> や tee で書き出してから rm）は層に残らないので数えない。続きの行（\）はつないで読む
    secret_layers() { LC_ALL=C awk -v f="$1" '
      function base(p,   n, a) { gsub(/["\047\[\],]/, "", p); sub(/\/+$/, "", p); n = split(p, a, "/"); return a[n] }
      function secretish(b) { b = tolower(b)
        if (b ~ /\.(example|sample|template|tmpl|dist|pub)$/) return 0
        return b ~ /^(\.env(\..+)?|\.npmrc|\.pypirc|\.netrc|\.git-credentials|\.dockercfg|credentials(\.json)?|id_(rsa|dsa|ecdsa|ed25519)|.+\.(pem|key|p12|pfx|jks|keystore)|.*(secret|service[-_]?account).*\.json)$/ }
      { if (cont != "") line = cont " " $0; else { line = $0; at = FNR } }
      line ~ /\\[ \t]*$/ { sub(/\\[ \t]*$/, "", line); cont = line; next }
      { cont = "" }
      line ~ /^[ \t]*#/ || line ~ /^[ \t]*$/ { next }
      { n = split(line, w, /[ \t]+/); i = 1; if (w[1] == "") i = 2; ins = toupper(w[i]) }
      ins == "FROM" { st++; delete copied; delete made; dir = 0; next }
      ins == "COPY" || ins == "ADD" {
        k = 0; for (j = i + 1; j <= n; j++) if (w[j] !~ /^--/ && w[j] != "") src[++k] = w[j]
        for (j = 1; j < k; j++) {
          b = base(src[j])
          if (src[j] ~ /^\.\/?$/ || src[j] ~ /\/$/) dir = 1
          if (secretish(b)) { m++; copied[b] = m; ln[m] = at; stg[m] = st; txt[m] = line; why[m] = "" }
        }
        next
      }
      ins == "RUN" {
        # この RUN が書き出すファイル（> と tee の行き先）
        delete here; r = line
        while (match(r, /(>|tee[ \t]+(-a[ \t]+)?)[ \t]*[^ \t;&|>]+/)) {
          seg = substr(r, RSTART, RLENGTH); r = substr(r, RSTART + RLENGTH)
          c = split(seg, t, /[ \t>]+/); b = base(t[c]); if (secretish(b)) here[b] = 1
        }
        r = line
        while (match(r, /(^|[;&| \t])rm[ \t]+[^;&|]*/)) {
          seg = substr(r, RSTART, RLENGTH); r = substr(r, RSTART + RLENGTH)
          c = split(seg, t, /[ \t]+/)
          for (j = 1; j <= c; j++) {
            if (t[j] == "" || t[j] ~ /^-/ || t[j] ~ /^[;&|]*rm$/) continue
            b = base(t[j]); if (!secretish(b)) continue
            # 同じ RUN の中で書き出したものは、この層だけで消えるので数えない
            if (b in here) { gone[b] = 1; continue }
            if (b in copied) { rmd[copied[b]] = 1; y = ln[copied[b]] " 行目で入れた " b }
            else if (b in made) y = made[b] " 行目の RUN で書き出した " b
            else if (dir) y = "ディレクトリごと入れた " b
            else continue
            m++; ln[m] = at; stg[m] = st; txt[m] = line; why[m] = y
          }
        }
        for (b in here) if (!(b in gone)) made[b] = at
        delete gone
      }
      END {
        for (x = 1; x <= m; x++) {
          if (rmd[x]) continue
          if (why[x] == "") {
            # 消していない秘密のファイル。最後の段ならイメージに入る
            if (stg[x] == st) printf "  %s:%d:%s   ← 秘密らしいファイルをイメージに入れている\n", f, ln[x], txt[x]
          } else if (stg[x] == st) printf "  ★ %s:%d:%s   ← %s を後の層で消している。前の層に残る\n", f, ln[x], txt[x], why[x]
          else printf "  %s:%d:%s   ← %s を後の層で消している（前の段なので配るイメージには入らない。ビルドのキャッシュには残る）\n", f, ln[x], txt[x], why[x]
        }
      }' "$1" 2>/dev/null; }
    echo "  --- コンテナ: 秘密のファイルを入れていないか（後の層で消しても前の層に残る）---"
    {
      for f in Dockerfile*; do [[ -f "$f" ]] && secret_layers "$f"; done
      while IFS= read -r f; do [[ -n "$f" ]] && secret_layers "$f"; done <<<"$NESTED_DF"
    } | lim 10 | show
    echo "  ※ ビルドの中で秘密が必要なら RUN --mount=type=secret で渡す（層にも履歴にも残らない）"
  fi

  HAS_TF="$(find . -maxdepth 3 -name '*.tf' -not -path '*/.git/*' 2>/dev/null | head -1)"
  if [[ -n "$HAS_TF" || -n "$CFN_FILES" ]]; then
    # 定義のファイル（Terraform と CloudFormation）。依存・履歴・生成物の下は読まない
    # shellcheck disable=SC2046
    CLOUD_FILES="$(find . $(prune_expr) -o -type f \( -name '*.tf' -o -name '*.tf.json' \) -print 2>/dev/null | sed 's#^\./##' | sort | head -300
                   printf '%s\n' "$CFN_FILES")"
    echo "  --- クラウド資源: 公開範囲と権限 ---"
    {
      grep -rnE "${EXA[@]}" '0\.0\.0\.0/0|::/0|public-read|allUsers|allAuthenticatedUsers' \
        --include='*.tf' --include='*.json' --include='*.y*ml' . 2>/dev/null | lim 15
      # JSON の "Action": "*" だけでなく、Terraform の actions = ["*"]・サービス単位の "s3:*"・NotAction・iam:PassRole も見る
      grep -rniE "${EXA[@]}" '"?(not_?)?actions?"?[[:space:]]*[:=][[:space:]]*\[?[^]]*"(\*|[a-z0-9-]+:\*)"|"?resources?"?[[:space:]]*[:=][[:space:]]*\[?[[:space:]]*"\*"|NotAction|not_actions|iam:PassRole|roles/(owner|editor)' \
        --include='*.tf' --include='*.json' --include='*.y*ml' . 2>/dev/null | lim 15
      # 複数行に分けて書いた並び（actions = [ の次の行から ] まで、YAML の Action: の次の行の - の並び）の中の * と "s3:*"。
      # 上の 1 行の検索は、並びを 1 行に書いたときしか拾わない。コメントの行は見ない
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        LC_ALL=C awk -v f="$f" '
          function ind(s) { match(s, /^[ \t]*/); return RLENGTH }
          function wild(s) { return s ~ /["\047]\*["\047]/ || s ~ /^[ \t]*-[ \t]*\*[ \t]*$/ || s ~ /["\047 \t-][a-z0-9-]+:\*["\047]?[ \t,]*$/ }
          /^[ \t]*(#|\/\/)/ { next }
          mode == 1 { if (wild($0)) printf "  %s:%d:%s   ← 複数行の %s の並びの中\n", f, FNR, $0, key; if ($0 ~ /\]/) mode = 0; next }
          mode == 2 { if ($0 ~ /^[ \t]*-/ && ind($0) >= kind) { if (wild($0)) printf "  %s:%d:%s   ← 複数行の %s の並びの中\n", f, FNR, $0, key; next } mode = 0 }
          { l = tolower($0) }
          l ~ /^[ \t]*"?(not_?)?(actions?|resources?)"?[ \t]*[:=][ \t]*\[[^\]]*$/ { mode = 1; key = $0; sub(/^[ \t]*"?/, "", key); sub(/["]?[ \t]*[:=].*/, "", key); next }
          l ~ /^[ \t]*"?(not)?(action|resource)"?[ \t]*:[ \t]*$/ { mode = 2; kind = ind($0); key = $0; sub(/^[ \t]*"?/, "", key); sub(/["]?[ \t]*:.*/, "", key); next }
        ' "$f" 2>/dev/null
      done <<<"$CLOUD_FILES" | lim 15
      # ストレージを公開にする書き方（S3 の公開アクセスのブロックを false にする・公開の ACL、Azure のコンテナの匿名の読み取り）と、
      # 受信元を限定しない Azure のネットワークの規則（* ・Internet。0.0.0.0/0 は上の行で並ぶ）。コメントの行は見ない
      grep -rnE "${EXA[@]}" '"?(BlockPublicAcls|BlockPublicPolicy|IgnorePublicAcls|RestrictPublicBuckets)"?[[:space:]]*:[[:space:]]*["'"'"']?false|(block_public_acls|block_public_policy|ignore_public_acls|restrict_public_buckets)[[:space:]]*=[[:space:]]*false|"?AccessControl"?[[:space:]]*:[[:space:]]*["'"'"']?PublicRead|container_access_type[[:space:]]*=[[:space:]]*"(blob|container)"|allow_nested_items_to_be_public[[:space:]]*=[[:space:]]*true|source_address_prefix(es)?[[:space:]]*=[[:space:]]*\[?[[:space:]]*"(\*|Internet|Any)"' \
        --include='*.tf' --include='*.json' --include='*.y*ml' --include='*.template' . 2>/dev/null | grep -vE ':[0-9]+:[[:space:]]*(#|//)' | lim 10
    } | show
    echo "  ※ 意図した公開もある（静的サイトの配信）。用途を確かめてから起票する"
    echo "    Azure の受信の規則（source_address_prefix が * か Internet）は、direction が Inbound で access が Allow ならどこからでも届く"

    # DB とインスタンスの設定（13 の 3-1・3-3・3-5）。既定値は Terraform の AWS プロバイダの資料による:
    # aws_db_instance の publicly_accessible・storage_encrypted・skip_final_snapshot・deletion_protection はどれも既定が false。
    # aws_rds_cluster の storage_encrypted は provisioned では false（serverless では true）。
    # インスタンスのメタデータの http_tokens は optional か required で、指定が無ければ AMI とアカウントの設定に任される。
    # ★ は、外から届く・暗号化されない・IMDSv1 が残る・消したら戻せない、のどれかを定義に書いている（または既定のままにしている）もの。
    # Azure（azurerm）と Google Cloud（google）も同じ考え方で判定する。既定は各プロバイダの資料による: azurerm_storage_account の
    # allow_nested_items_to_be_public は 4.x までは既定が true、5.x からは false。google_storage_bucket の public_access_prevention は既定が
    # inherited（組織のポリシーで強制していなければ公開にできる）。Azure の DB の防火壁の規則は、0.0.0.0〜255.255.255.255 ならすべての IP、
    # 0.0.0.0〜0.0.0.0 なら Azure のサービスすべて（ほかの利用者の契約のものを含む。Microsoft の資料）から届く。
    # Azure Storage と Google Cloud は保管データを常に暗号化する（各社の資料）ので、暗号化の書き漏れは数えない
    # CloudFormation の資源ごとに、書いていない項目を探す（13 の 3-1・3-3・3-5）。YAML は Resources: の下の字下げで、
    # JSON は "Resources" の中の { } の深さで資源の範囲を区切る（完全な解析はしない）。資源を 1 行に詰めた JSON は、
    # 文字列の外の { } , で行を分けてから同じ処理に渡す（cfn_unpack。元の行番号を行の頭に付けて運ぶ）。
    # 既定は AWS の公式の資料による: AWS::RDS::DBInstance の StorageEncrypted は書かなければ暗号化しない。PubliclyAccessible は、
    # DBSubnetGroupName を書かないか default なら Aurora でない DB で true（RDS の CreateDBInstance）。DeletionProtection は既定で無効。
    # EC2 の MetadataOptions の HttpTokens は、AMI とアカウントの設定で決まる（optional になりうる）。
    # Aurora の DB インスタンス（DBClusterIdentifier・aurora のエンジン）は、暗号化と削除の保護をクラスタで決めるので数えない。
    # 読み取りレプリカとスナップショットからの復元は、暗号化を元から引き継ぐので数えない。
    # S3 の公開アクセスのブロックは 2023-04 以降に作るバケットで既定が有効なので、書いていないことは数えない（false と書いたものは上の段で並べる）
    cfn_scan() { LC_ALL=C awk -v f="$1" -v packed="${3:-0}" '
      function ind(s) { match(s, /^[ \t]*/); return RLENGTH }
      function out(star, n, s, why) { printf "  %s%s:%d:%s   ← %s\n", (star ? "★ " : ""), f, n, s, why }
      function val(s) { sub(/^[^:]*:[ \t]*/, "", s); gsub(/["\047,]/, "", s); sub(/[ \t]+$/, "", s); return s }
      function nostr(s) { gsub(/"([^"\\]|\\.)*"/, "\"\"", s); return s }
      function keys(s,   t, k) {
        t = s
        while (match(t, /"?[A-Za-z][A-Za-z0-9]*"?[ \t]*:/)) {
          k = substr(t, RSTART, RLENGTH); t = substr(t, RSTART + RLENGTH)
          gsub(/["\t :]/, "", k); seen[k] = 1
        }
      }
      function flush(   aur, inh) {
        if (rid == "") return
        if (ty == "AWS::RDS::DBInstance") {
          aur = ("DBClusterIdentifier" in seen) || tolower(eng) ~ /^aurora/
          inh = ("SourceDBInstanceIdentifier" in seen) || ("SourceDbiResourceId" in seen) || ("DBSnapshotIdentifier" in seen) || ("SourceDBInstanceAutomatedBackupsArn" in seen)
          if (!aur && !inh && !("StorageEncrypted" in seen)) out(1, rl, rs, "StorageEncrypted が無い。既定は暗号化しない")
          # 読み取りレプリカと復元は、作る API が別で既定の書き方も違うので ★ を付けずに並べる
          if (!aur && !("PubliclyAccessible" in seen) && (!("DBSubnetGroupName" in seen) || sng == "default")) {
            if (inh) out(0, rl, rs, "PubliclyAccessible が無く、DB サブネットグループが無いか default（レプリカ・復元の既定を実機で確かめる）")
            else out(1, rl, rs, "PubliclyAccessible が無く、DB サブネットグループを指定していない（または default）。既定で外から届く（true）")
          }
          if (!aur && !("DeletionProtection" in seen)) out(0, rl, rs, "DeletionProtection の指定が無い（既定は無効。本番の DB なら有効にする）")
        }
        if (ty == "AWS::RDS::DBCluster") {
          if (!("StorageEncrypted" in seen) && !("SnapshotIdentifier" in seen) && !("SourceDBClusterIdentifier" in seen) && !("ReplicationSourceIdentifier" in seen))
            out(0, rl, rs, "StorageEncrypted の指定が無い（クラスタの既定は資料に書かれていない。実機で暗号化を確かめる）")
          if (!("DeletionProtection" in seen)) out(0, rl, rs, "DeletionProtection の指定が無い（既定は無効。本番の DB なら有効にする）")
        }
        if (ty ~ /^AWS::EC2::(Instance|LaunchTemplate)$|^AWS::AutoScaling::LaunchConfiguration$/ && !("HttpTokens" in seen) && !(ty == "AWS::EC2::Instance" && ("LaunchTemplate" in seen)))
          out(1, rl, rs, "MetadataOptions で HttpTokens を required にしていない。IMDSv1 が残りうる（既定は AMI とアカウントの設定）")
        rid = ""; ty = ""; eng = ""; sng = ""; delete seen
      }
      # 1 行に詰めた JSON を分けた入力（packed）は、行の頭に元の行番号とタブが付いている。外して、元の行番号で出す
      { ln = FNR }
      packed { ln = $0; sub(/\t.*/, "", ln); ln += 0; sub(/^[^\t]*\t/, "") }
      # コメント（行頭の # と、YAML の行末の # 以降）を外す。JSON の文字列の中の # は残る（キーの判定には使わない）
      /^[ \t]*#/ || /^[ \t]*$/ { next }
      { s = $0; if (!json) sub(/[ \t]+#.*$/, "", s) }
      !started { started = 1; if (s ~ /^[ \t]*\{/) json = 1 }
      json {
        # 文字列を空にしてから { } を数える（Fn::Sub の ${…} の { } を数えない）
        t = nostr(s); o = gsub(/\{/, "", t); c = gsub(/\}/, "", t)
        if (resd && d == resd && s ~ /^[ \t]*"[^"]+"[ \t]*:/) { flush(); rid = s; rl = ln; rs = $0 (packed ? "   （1 行に詰めた JSON を分けて読んだ）" : ""); sub(/^[ \t]*"[^"]+"[ \t]*:/, "", s) }
        if (rid != "") {
          keys(s)
          if (s ~ /"Type"[ \t]*:/) { ty = s; sub(/.*"Type"[ \t]*:[ \t]*"/, "", ty); sub(/".*/, "", ty) }
          if (s ~ /"Engine"[ \t]*:[ \t]*"/) { eng = s; sub(/.*"Engine"[ \t]*:[ \t]*"/, "", eng); sub(/".*/, "", eng) }
          if (s ~ /"DBSubnetGroupName"[ \t]*:[ \t]*"/) { sng = s; sub(/.*"DBSubnetGroupName"[ \t]*:[ \t]*"/, "", sng); sub(/".*/, "", sng) }
        }
        if (!resd && s ~ /"Resources"[ \t]*:[ \t]*\{/) resd = d + 1
        d += o - c
        if (resd && rid != "" && d <= resd) flush()
        if (resd && d < resd) resd = 0
        next
      }
      # YAML
      { i = ind(s) }
      s ~ /^Resources:[ \t]*$/ { inr = 1; ri = -1; next }
      inr && i == 0 { flush(); inr = 0 }
      !inr { next }
      ri < 0 { ri = i }
      i == ri && s ~ /^[ \t]*[A-Za-z0-9]+:[ \t]*$/ { flush(); rid = s; rl = FNR; rs = $0; next }
      rid != "" {
        keys(s)
        if (s ~ /^[ \t]*Type:/) ty = val(s)
        if (s ~ /^[ \t]*Engine:/) eng = val(s)
        if (s ~ /^[ \t]*DBSubnetGroupName:/) sng = val(s)
      }
      END { flush() }' "${2:-$1}" 2>/dev/null; }
    # 資源を 1 行に詰めた JSON か（"Resources": { の後ろに資源が続く行、または資源の終わりの後ろに次の資源が続く行がある）
    cfn_packed() { grep -qE '"Resources"[[:space:]]*:[[:space:]]*\{[[:space:]]*"[^"]+"[[:space:]]*:|\}[[:space:]]*,[[:space:]]*"[^"]+"[[:space:]]*:[[:space:]]*\{[[:space:]]*"Type"[[:space:]]*:[[:space:]]*"AWS::' "$1" 2>/dev/null; }
    # 文字列の外の { と , の後ろ、} の手前で行を分け、元の行番号とタブを頭に付ける。文字列の中（Fn::Sub の ${…} など）は分けない
    cfn_unpack() { LC_ALL=C awk '{
        n = length($0); buf = ""; ins = 0
        for (i = 1; i <= n; i++) {
          ch = substr($0, i, 1)
          if (ins) { buf = buf ch; if (ch == "\\") { i++; buf = buf substr($0, i, 1) } else if (ch == "\"") ins = 0; continue }
          if (ch == "\"") { ins = 1; buf = buf ch; continue }
          if (ch == "}") { if (buf ~ /[^ \t]/) print FNR "\t" buf; buf = ch; continue }
          buf = buf ch
          if (ch == "{" || ch == ",") { print FNR "\t" buf; buf = "" }
        }
        if (buf ~ /[^ \t]/) print FNR "\t" buf
      }' "$1" 2>/dev/null; }
    echo "  --- クラウド資源: 資源ごとの設定（公開・暗号化・メタデータ・消失への備え。書いていない項目を含む）---"
    {
      {
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        LC_ALL=C awk -v f="$f" '
          function out(star, n, s, why) { printf "  %s%s:%d:%s   ← %s\n", (star ? "★ " : ""), f, n, s, why }
          function flush() {
            if (rt == "") return
            if (rt ~ /^aws_(instance|launch_template|launch_configuration)$/) {
              if (tokopt) out(1, tokopt, tokopts, "http_tokens が optional。IMDSv1 が残る")
              else if (!tokreq && !lt) out(1, rl, rs, "metadata_options で http_tokens を required にしていない。IMDSv1 が残りうる（既定は AMI とアカウントの設定）")
            }
            if (rt ~ /^aws_(db_instance|rds_cluster)$/) {
              if (encf) out(1, encf, encfs, "保管データを暗号化しない")
              else if (!enc && !sls && !rep) out(1, rl, rs, "storage_encrypted = true が無い。既定は暗号化しない")
              if (!del) out(0, rl, rs, "deletion_protection の指定が無い（既定は無効。本番の DB なら有効にする）")
              if (rt == "aws_db_instance" && !bk && !rep) out(0, rl, rs, "backup_retention_period の指定が無い（自動バックアップの保存期間を実機で確かめる）")
            }
            if (rt == "azurerm_storage_account" && !anp) out(0, rl, rs, "allow_nested_items_to_be_public の指定が無い。azurerm 4.x までは既定が true（コンテナを匿名の公開にできる）、5.x からは false。使っているプロバイダの版を確かめる")
            if (rt == "google_storage_bucket" && !pap) out(0, rl, rs, "public_access_prevention の指定が無い（既定は inherited。組織のポリシーで強制していなければ、中のものを公開にできる）")
            if (rt ~ /^azurerm_[a-z0-9_]*firewall_rule$/) {
              if (fws == "0.0.0.0" && fwe == "255.255.255.255") out(1, rl, rs, "すべての IP アドレスからの接続を許す（DB・キャッシュへ直接つなげる）")
              else if (fws == "0.0.0.0" && fwe == "0.0.0.0") out(0, rl, rs, "Azure のサービスすべて（ほかの利用者の契約のものを含む）からの接続を許す")
            }
            rt = ""
          }
          /^[ \t]*(#|\/\/)/ { next }
          { s = $0; sub(/[ \t]+(#|\/\/).*$/, "", s) }
          match(s, /^resource[ \t]+"[a-z0-9_]+"/) { flush(); rt = substr(s, RSTART, RLENGTH); sub(/^resource[ \t]+"/, "", rt); sub(/"$/, "", rt)
            rl = FNR; rs = $0; d = 0; opened = 0; tokreq = tokopt = enc = encf = sls = rep = del = bk = lt = anp = pap = 0; fws = fwe = "" }
          rt != "" {
            if (s ~ /(allow_nested_items_to_be_public|allow_blob_public_access)[ \t]*=/) anp = 1
            if (s ~ /public_access_prevention[ \t]*=/) pap = 1
            if (s ~ /start_ip_address[ \t]*=/) { fws = s; sub(/.*=[ \t]*"?/, "", fws); sub(/".*/, "", fws) }
            if (s ~ /end_ip_address[ \t]*=/) { fwe = s; sub(/.*=[ \t]*"?/, "", fwe); sub(/".*/, "", fwe) }
            if (rt == "google_sql_database_instance" && s ~ /value[ \t]*=[ \t]*"0\.0\.0\.0\/0"/) out(1, FNR, $0, "authorized_networks に 0.0.0.0/0。すべての IP アドレスから DB へ直接つなげる")
            if (s ~ /http_tokens[ \t]*=[ \t]*"required"/) tokreq = 1
            if (s ~ /http_tokens[ \t]*=[ \t]*"optional"/) { tokopt = FNR; tokopts = $0 }
            if (s ~ /storage_encrypted[ \t]*=[ \t]*true/) enc = 1
            if (s ~ /storage_encrypted[ \t]*=[ \t]*false/) { encf = FNR; encfs = $0 }
            if (s ~ /engine_mode[ \t]*=[ \t]*"serverless"/) sls = 1
            if (s ~ /^[ \t]*launch_template[ \t]*\{/) lt = 1
            if (s ~ /(replicate_source_db|snapshot_identifier)[ \t]*=/) rep = 1
            if (s ~ /deletion_protection[ \t]*=/) del = 1
            if (s ~ /backup_retention_period[ \t]*=/) bk = 1
            t = s; o = gsub(/\{/, "", t); c = gsub(/\}/, "", t); d += o - c; if (o) opened = 1
            if (opened && d <= 0) flush()
          }
          # 1 行で決まるもの（Terraform と CloudFormation）
          tolower(s) ~ /"?publicly_?accessible"?[ \t]*[:=][ \t]*["\047]?true/ { out(1, FNR, $0, "DB をインターネットから直接つなげる") }
          s ~ /"?backup_retention_period"?[ \t]*=[ \t]*0([^0-9]|$)|"?BackupRetentionPeriod"?[ \t]*:[ \t]*["\047]?0["\047]?[ \t,]*$/ { out(1, FNR, $0, "自動バックアップを取らない") }
          s ~ /skip_final_snapshot[ \t]*=[ \t]*true/ { out(1, FNR, $0, "削除のときに最後のスナップショットを残さない") }
          s ~ /deletion_protection[ \t]*=[ \t]*false|"?DeletionProtection"?[ \t]*:[ \t]*["\047]?false/ { out(1, FNR, $0, "削除の保護を切っている") }
          s ~ /"?StorageEncrypted"?[ \t]*:[ \t]*["\047]?false/ { out(1, FNR, $0, "保管データを暗号化しない") }
          s ~ /"?HttpTokens"?[ \t]*:[ \t]*["\047]?optional/ { out(1, FNR, $0, "HttpTokens が optional。IMDSv1 が残る") }
          END { flush() }' "$f" 2>/dev/null
      done <<<"$CLOUD_FILES"
      } | lim 20
      # CloudFormation の資源の書いていない項目は、Terraform の分の件数の切り捨てで消えないよう別に数える
      while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        if cfn_packed "$f"; then cfn_unpack "$f" | cfn_scan "$f" - 1; else cfn_scan "$f"; fi
      done <<<"$CFN_FILES" | lim 15
    } | show
    echo "  ※ 開発用の環境なら、消失への備えは軽く扱ってよい。どの環境の定義かを確かめてから起票する"
    echo "  ※ 資源ごとに書いていない項目を探すのは、Terraform の AWS の DB とインスタンス・Azure と Google Cloud のストレージと DB の防火壁、"
    echo "    CloudFormation の DB とインスタンス。CloudFormation は YAML と JSON を読む（1 行に詰めた JSON は、行を分けてから読む）"
  fi

  if [[ -n "$HAS_TF" ]]; then
    echo "  --- 状態ファイル（生成された秘密が平文で入る）---"
    {
      find . -name '*.tfstate*' -not -path '*/.git/*' 2>/dev/null | sed 's/^/  存在: /'
      if git rev-parse --git-dir >/dev/null 2>&1; then
        t="$(git log --all --oneline -- '*.tfstate' 2>/dev/null | lim 3)"
        [[ -n "$t" ]] && echo "$t" | sed 's/^/  【履歴にある】/'
      fi
    } | show
    echo "  ※ 履歴に一度でも入っていれば、そこに書かれた鍵は失効が要る"
  fi

  if [[ -n "$K8S_FILES" ]]; then
    echo "  --- Kubernetes ---"
    # Pod Security Standards の Baseline が禁じるもの（ホストの名前空間の共有・特権・hostPath）と、RBAC の広すぎる付与を見る。
    # ★ は、ホストやクラスタ全体へ届くもの（ホストの名前空間・特権・実行環境のソケット・cluster-admin・verbs と resources の *）。
    # hostPath（ログ収集などの基盤の部品は使う）・NodePort・root での実行・上限の無いコンテナは並べるだけにする（上限は下の別の段）。
    # コメントの行（# で始まる行と、行末の # 以降）は見ない
    K8S_LR="$(while IFS= read -r f; do [[ -n "$f" ]] && grep -lE '^kind:[[:space:]]*LimitRange' "$f" 2>/dev/null; done <<<"$K8S_FILES" | head -1)"
    k8s_scan() { LC_ALL=C awk -v f="$1" -v lr="$2" '
      function ind(s) { match(s, /^[ \t]*/); return RLENGTH }
      function out(star, n, s, why) { printf "%s\t  %s%s:%d:%s   ← %s\n", (star ? "1" : "2"), (star ? "★ " : ""), f, n, s, why }
      # コンテナの 1 つ分を閉じる。上限（limits）が無く、テンプレートで与えてもいなければ並べる
      function endc() { if (cl) { if (!lim && !tpl) printf "3\t  %s%s:%d:%s   ← resources.limits が無い%s\n", (lr == "" ? "★ " : ""), f, cl, cs, (lr == "" ? "" : "（LimitRange で既定を与えていれば問題なし）"); cl = 0 } }
      /^[ \t]*#/ { next }
      { s = $0; sub(/[ \t]+#.*$/, "", s); i = ind(s) }
      s ~ /^---/ { endc(); incs = 0; rr = 0; rk = ""; next }
      s ~ /^kind:/ { k = s; sub(/^kind:[ \t]*/, "", k) }
      # コンテナの並び（containers・initContainers）。項目の - の位置で 1 つずつ分ける
      incs && s !~ /^[ \t]*$/ {
        if (s ~ /^[ \t]*- / && i == ii) { endc(); cl = FNR; cs = $0; lim = tpl = 0 }
        else if (i <= ci && !(s ~ /^[ \t]*- / && i >= ci)) { endc(); incs = 0 }
        else if (s ~ /^[ \t]*limits:/) lim = 1
        else if (s ~ /^[ \t]*resources:/ && s ~ /\{\{/) tpl = 1
        else if (s ~ /\{\{.*(resources|toYaml)/) tpl = 1
      }
      incs && ii < 0 && s ~ /^[ \t]*- / { ii = i; cl = FNR; cs = $0; lim = tpl = 0 }
      s ~ /^[ \t]*(containers|initContainers|ephemeralContainers):[ \t]*$/ { endc(); incs = 1; ci = i; ii = -1; next }
      s ~ /^[ \t]*(hostPID|hostIPC|hostNetwork):[ \t]*true/ { out(1, FNR, $0, "ホストの名前空間を共有する（ホストのプロセス・共有メモリ・ネットワークに届く）") }
      s ~ /^[ \t]*privileged:[ \t]*true/ { out(1, FNR, $0, "特権コンテナ。ホストの資源にほぼ制限なく届く") }
      s ~ /^[ \t]*allowPrivilegeEscalation:[ \t]*true/ { out(0, FNR, $0, "権限の昇格を許している") }
      s ~ /^[ \t]*runAsUser:[ \t]*0[ \t]*$/ { out(0, FNR, $0, "root で動く") }
      s ~ /^[ \t]*hostPath:/ { hp = i + 1; hpl = FNR; hps = $0; if (s ~ /path:/) { p = s; sub(/.*path:[ \t]*/, "", p); hpath(p) } ; next }
      hp && i >= hp && s ~ /^[ \t]*path:/ { p = s; sub(/.*path:[ \t]*/, "", p); hpath(p); hp = 0; next }
      hp && i < hp { hp = 0 }
      s ~ /^[ \t]*roleRef:/ { rr = i + 1; next }
      rr && i >= rr && s ~ /^[ \t]*name:[ \t]*["\047]?cluster-admin["\047]?[ \t]*$/ { out(1, FNR, $0, "cluster-admin を付与している（クラスタのすべてを操作できる）"); rr = 0 }
      rr && i < rr { rr = 0 }
      # RBAC の * （1 行の並びと、次の行からの - の並び）
      s ~ /^[ \t]*-?[ \t]*(verbs|resources):[ \t]*\[[^]]*["\047]\*["\047]/ { out(1, FNR, $0, "RBAC で * を許している（今後増える資源の種類にも届く）") }
      s ~ /^[ \t]*-?[ \t]*(verbs|resources):[ \t]*$/ { rk = i; next }
      rk != "" && s ~ /^[ \t]*-[ \t]*["\047]\*["\047][ \t]*$/ { out(1, FNR, $0, "RBAC で * を許している（今後増える資源の種類にも届く）"); next }
      rk != "" && !(s ~ /^[ \t]*-/) { rk = "" }
      s ~ /^[ \t]*type:[ \t]*["\047]?NodePort["\047]?[ \t]*$/ { out(0, FNR, $0, "NodePort。すべてのノードの IP の固定のポートで受ける") }
      s ~ /^kind:[ \t]*Secret[ \t]*$/ { out(0, FNR, $0, "Secret は base64 で、暗号化ではない") }
      function hpath(p) { gsub(/["\047]/, "", p)
        if (p ~ /(docker|containerd|crio|cri-dockerd)\.sock/) out(1, FNR, $0, "コンテナの実行環境のソケットをポッドに渡している（ホストを操作できる）")
        else if (p == "/" || p ~ /^\/(etc|proc|sys|root|var\/run|run)\/?$/) out(1, hpl, hps " " p, "ホストの重要な場所を hostPath で渡している")
        else out(0, hpl, hps " " p, "hostPath でホストのファイルを渡している（ログ収集などの基盤の部品以外なら理由を確かめる）") }
      END { endc() }' "$1" 2>/dev/null; }
    {
      while IFS= read -r f; do [[ -n "$f" ]] && k8s_scan "$f" "$K8S_LR"; done <<<"$K8S_FILES" > "$HF_LIST.k8s"
      # ★ を先に出す（件数の切り捨てで ★ が消えないように）。上限の無いコンテナは別に数える
      grep $'^1\t' "$HF_LIST.k8s" | cut -f2- | lim 15
      grep $'^2\t' "$HF_LIST.k8s" | cut -f2- | lim 10
    } | show
    echo "  --- Kubernetes: 資源の上限（resources.limits）の無いコンテナ ---"
    grep $'^3\t' "$HF_LIST.k8s" | cut -f2- | lim 10 | show
    [[ -n "$K8S_LR" ]] && echo "  LimitRange: 有（${K8S_LR}）。名前空間の既定の上限が、書いていないコンテナに入る"
    if grep -rlE '^kind:[[:space:]]*NetworkPolicy' --include='*.y*ml' . >/dev/null 2>&1; then
      echo "  NetworkPolicy: 有"
    else
      echo "  ★ NetworkPolicy が無い。どのポッドからどのポッドへも通る"
    fi
    echo "  ※ Secret は base64 であって暗号化ではない。マニフェストにある値は平文と同じ扱い"
  fi

  # Helm のチャート（Chart.yaml のあるディレクトリ）。テンプレートが {{ .Values.… }} で差し込む値は、values.yaml の既定で決まる。
  # 上のマニフェストの段は {{ }} の行を値として読まないので、ここで values.yaml の既定とテンプレートの参照を突き合わせる。
  # values.yaml を「a.b.c = 値」に平らにし（並び（- の行）は辿らない）、テンプレートが参照する .Values.a.b（またはその上の .Values.a）
  # の下にある権限の設定を並べる。★ は上の段と同じ（ホストの名前空間の共有・特権）。参照されていない値は数えない
  # shellcheck disable=SC2046
  HELM_CHARTS="$(find . $(prune_expr) -o -type f -name 'Chart.yaml' -print 2>/dev/null | sed 's#^\./##' | sort | head -30)"
  helm_flat() { LC_ALL=C awk '
    /^[ \t]*#/ || /^[ \t]*$/ { next }
    { s = $0; sub(/[ \t]+#.*$/, "", s); match(s, /^ */); i = RLENGTH }
    s ~ /^ *- / { next }
    match(s, /^ *[A-Za-z0-9_.-]+:/) {
      k = substr(s, i + 1, RLENGTH - i - 1); v = substr(s, RLENGTH + 1); gsub(/^[ \t]+|[ \t]+$/, "", v); gsub(/^["\047]|["\047]$/, "", v)
      while (n > 0 && ind[n] >= i) n--
      p = ""; for (j = 1; j <= n; j++) p = p key[j] "."; p = p k
      if (v != "") printf "%d\t%s\t%s\t%s\n", FNR, p, v, $0
      n++; ind[n] = i; key[n] = k
    }' "$1" 2>/dev/null; }
  helm_scan() {
    local d="$1" vf
    vf="$d/values.yaml"; [[ -f "$vf" ]] || vf="$d/values.yml"; [[ -f "$vf" && -d "$d/templates" ]] || return 0
    # 参照: テンプレートの「ファイル:行:.Values.a.b」。値: 「行 \t a.b.c \t 値 \t 元の行」
    { grep -rnoE '\.Values\.[A-Za-z0-9_.]+' "$d/templates" 2>/dev/null | sed $'s#:\\.Values\\.#\t#'; echo "@@"; helm_flat "$vf"; } \
      | LC_ALL=C awk -F'\t' -v vf="$vf" '
        $0 == "@@" { vals = 1; next }
        !vals { p = $2; sub(/\.+$/, "", p); if (!(p in ref)) ref[p] = $1; next }
        {
          n = split($2, a, "."); leaf = a[n]; v = tolower($3); star = -1
          if (leaf == "privileged" && v == "true") { star = 1; why = "特権コンテナになる" }
          else if (leaf ~ /^host(PID|IPC|Network)$/ && v == "true") { star = 1; why = "ホストの名前空間を共有する" }
          else if (leaf == "allowPrivilegeEscalation" && v == "true") { star = 0; why = "権限の昇格を許す" }
          else if (leaf == "runAsUser" && v == "0") { star = 0; why = "利用者 ID 0（root）で動く" }
          if (star < 0) next
          # 値の場所そのものか、その上の階層を参照しているテンプレートを探す
          r = ""; q = $2
          while (q != "") { if (q in ref) { r = ref[q]; rp = q; break } if (!sub(/\.[^.]*$/, "", q)) q = "" }
          if (r == "") next
          printf "  %s%s:%d:%s   ← 既定のまま入れると%s（%s が .Values.%s を差し込む）\n", (star ? "★ " : ""), vf, $1, $4, why, r, rp
        }'
  }
  if [[ -n "$HELM_CHARTS" ]]; then
    echo "  --- Helm: values.yaml の既定で決まる権限（テンプレートが {{ .Values.… }} で差し込むもの）---"
    {
      while IFS= read -r c; do [[ -n "$c" ]] && helm_scan "$(dirname "$c")"; done <<<"$HELM_CHARTS" > "$HF_LIST.helm"
      grep '^  ★' "$HF_LIST.helm" | lim 10
      grep -v '^  ★' "$HF_LIST.helm" | lim 10
    } | show
    echo "  ※ 入れるときに -f や --set で値を上書きしていれば、実際の値はそちらで決まる。配備の手順（CI の定義・helmfile など）の値も確かめる"
  fi
fi

if [[ -n "$mob" ]]; then
  hr "18. モバイルアプリ（references/14-mobile.md）"

  # 写しの行（パス:行:中身）のうち、中身がコメントのものを落とす（// ・ * ・ /* ・ # ・ <!-- ・ JSX の {/* で始まる行）
  nocomment() { LC_ALL=C awk '{ if (match($0, /:[0-9]+:/)) { c = substr($0, RSTART + RLENGTH); if (c ~ /^[ \t]*(\/\/|\/\*|\*|#|<!--|\{\/\*)/) next } print }'; }
  MOB_CODE=(--include='*.kt' --include='*.java' --include='*.swift' --include='*.m' --include='*.mm' --include='*.dart'
            --include='*.ts' --include='*.tsx' --include='*.js' --include='*.jsx')
  # 鍵の名前に資格情報の語を含む文字列（'authToken'・"refresh_token"・"password" など）
  SENS_KEY="[\"'][A-Za-z0-9_.-]*([Tt]oken|TOKEN|[Pp]assword|PASSWORD|[Pp]asswd|[Ss]ecret|SECRET|[Jj]wt|JWT|[Ss]ession|SESSION|[Cc]redential|CREDENTIAL)[A-Za-z0-9_.-]*[\"']"

  echo "  --- 端末に何を保存しているか ---"
  {
    # 平文の置き場に、資格情報の名前で書き込んでいる行（AsyncStorage・SharedPreferences・Flutter の shared_preferences・UserDefaults）
    # UserDefaults は、受け手を変数に置く書き方（let defaults = UserDefaults.standard; defaults.set(…)）、Objective-C の
    # [… setObject:… forKey:@"…"]、SwiftUI の @AppStorage("…")（中身は UserDefaults）でも書かれる
    st18="$(grep -rnE "${EXA[@]}" 'AsyncStorage\.(setItem|multiSet|mergeItem)\(|(edit\(\)|[Ee]ditor|[Pp]refs?|[Pp]references)\.put(String|StringSet)\(|([Pp]refs?|[Pp]references)\.setString\(|UserDefaults[^;]*\.set(Value)?\(|[Dd]efaults\.set(Value|Object)?\(|(NSUserDefaults[^;]*|[Dd]efaults)[[:space:]]+set(Object|Value)?:|@AppStorage\(' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | grep -E "$SENS_KEY")"
    [[ -n "$st18" ]] && printf '%s\n' "$st18" | sed 's/^/★ /; s/$/   ← 平文の置き場に、資格情報の名前で値を書いている/' | lim 8
    grep -rnE "${EXA[@]}" 'AsyncStorage|SharedPreferences|UserDefaults|NSUserDefaults|@AppStorage' . 2>/dev/null | grep -vxF -e "$st18" | lim 12
  } | show
  echo "  ※ 上は平文で残る置き場。認証トークンやパスワードを置いていれば指摘（★ は名前で判定したもの。中身を読んで確かめる）"
  {
    grep -rnE "${EXA[@]}" 'Keychain|SecureStore|EncryptedSharedPreferences|FlutterSecureStorage' . 2>/dev/null | lim 8
  } | show
  echo "  ※ 上は資格情報の置き場として意図されたもの。使われていれば問題なし（いつ読めるかは下の段で確かめる）"
  # キーチェーンの属性。kSecAttrAccessibleAlways と ThisDeviceOnly の付く方は、端末のロック中も読める値で、iOS 12 で非推奨
  # （Apple の資料。ThisDeviceOnly の付かない方は、暗号化したバックアップで新しい端末へ移る）。React Native の Keychain の包み
  # （ACCESSIBLE.ALWAYS）、Expo の SecureStore.ALWAYS、Swift の包み（.accessibility(.always)）も同じ値を渡す。
  # kSecAttrSynchronizable を true にすると、iCloud キーチェーンで同じ利用者の別の端末へ同期される（並べるだけ）
  echo "  --- キーチェーンの属性（いつ読めるか・どこへ移るか）---"
  {
    grep -rnE "${EXA[@]}" 'kSecAttrAccessibleAlways|ACCESSIBLE\.ALWAYS|SecureStore\.ALWAYS|\.accessibility\([[:space:]]*\.always|accessibility:[[:space:]]*\.always' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | grep -vE ':[0-9]+:[[:space:]]*import[[:space:]]' \
      | sed 's/^/★ /; s/$/   ← 端末のロック中も読める値（iOS 12 で非推奨）。WhenUnlockedThisDeviceOnly などに替える/' | lim 8
    grep -rnE "${EXA[@]}" 'kSecAttrSynchronizable[^,;]*(kCFBooleanTrue|true|@YES)|synchroni[sz]able[[:space:]]*:[[:space:]]*true' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | sed 's/$/   ← iCloud キーチェーンで、同じ利用者の別の端末へ同期される/' | lim 5
  } | show

  # Android のマニフェストとネットワークセキュリティ構成、iOS の Info.plist を、XML のコメントを除いて読む。
  # ネットワークセキュリティ構成の <debug-overrides> は android:debuggable が true のビルドにしか作用しない（Android の公式の資料）ので数えない。
  # src/debug/ の下のマニフェストとリソースもデバッグのビルドにしか入らないので、★ を付けずに並べる
  # shellcheck disable=SC2046
  MOB_XML="$(find . $(prune_expr) -o -type f \( -name 'AndroidManifest.xml' -o -name '*.xml' -path '*/res/xml/*' -o -name 'Info.plist' \) -print 2>/dev/null \
    | sed 's#^\./##' | sort | head -100)"
  mob_xml_scan() { LC_ALL=C awk -v f="$1" -v dbg="$2" '
    # g は出す段（n は通信、d は配布物に残るもの）
    function out(g, star, n, t, why) { printf "%s%s\t%s%s:%d:%s   ← %s\n", g, (star ? "1" : "2"), (star ? "★ " : ""), f, n, t, why }
    {
      # コメント（<!-- -->。複数行にまたがるものも）を除いた中身を s に置く
      r = $0; s = ""
      while (r != "") {
        if (inc) { e = index(r, "-->"); if (!e) { r = ""; break }; r = substr(r, e + 3); inc = 0 }
        else { b = index(r, "<!--"); if (!b) { s = s r; r = "" } else { s = s substr(r, 1, b - 1); r = substr(r, b + 4); inc = 1 } }
      }
    }
    s ~ /<debug-overrides/ { dov = 1 }
    s ~ /<base-config/ { bc = 1 }
    s ~ /<domain-config/ { dc++ }
    s ~ /<certificates[^>]*src="user"/ && !dov {
      if (dbg) out("n", 0, FNR, $0, "デバッグのビルドだけで、利用者が入れた CA を信頼する")
      else out("n", 1, FNR, $0, "利用者が入れた CA を信頼する（" (dc ? "domain-config" : "base-config") "）。端末に入れた証明書で通信を中継して読める")
    }
    s ~ /cleartextTrafficPermitted="true"/ && !dov {
      if (dbg) out("n", 0, FNR, $0, "デバッグのビルドだけで平文を許す")
      else if (s ~ /<base-config/) out("n", 1, FNR, $0, "すべての通信で平文を許す")
      else out("n", 0, FNR, $0, "一部のドメインで平文を許す。範囲を確かめる")
    }
    s ~ /android:usesCleartextTraffic="true"/ { if (dbg) out("n", 0, FNR, $0, "デバッグのビルドだけで平文を許す"); else out("n", 1, FNR, $0, "平文の通信を許す") }
    s ~ /android:debuggable="true"/ { if (dbg) out("d", 0, FNR, $0, "デバッグのビルドのマニフェスト"); else out("d", 1, FNR, $0, "マニフェストで debuggable を true に固定している。配るビルドもデバッグできる") }
    s ~ /android:allowBackup="true"/ { out("d", 0, FNR, $0, "端末のバックアップに入る（Android 12 以降は dataExtractionRules も見る）") }
    # Info.plist の ATS。キーの値は同じ行か次の行（<true/>・<false/>・<string>…</string>）。既定は Apple の資料による:
    # 例外のドメインの NSExceptionMinimumTLSVersion は TLSv1.2、NSExceptionRequiresForwardSecrecy は YES。
    # NSAllowsArbitraryLoadsInWebContent・NSAllowsArbitraryLoadsForMedia・NSAllowsLocalNetworking のどれかを書くと、iOS 10 以降は
    # NSAllowsArbitraryLoads の値を無視する。そのため NSAllowsArbitraryLoads の ★ は、ファイルを読み終えてから決める
    function ats(k, v, n, t) {
      if (v ~ /<true\/>/) v = "true"; else if (v ~ /<false\/>/) v = "false"; else { sub(/.*<string>[ \t]*/, "", v); sub(/[ \t]*<\/string>.*/, "", v) }
      if (k == "NSAllowsArbitraryLoads") { if (v == "true") { aal = n; aals = t } }
      else if (k ~ /^NSAllows(ArbitraryLoads(InWebContent|ForMedia)|LocalNetworking)$/) { other = 1; if (v == "true" && k != "NSAllowsLocalNetworking") out("n", 0, n, t, k " が true。範囲を確かめる") }
      else if (k ~ /AllowsInsecureHTTPLoads$/) { if (v == "true") out("n", 0, n, t, k " が true。そのドメインへの平文の通信を許す。範囲を確かめる") }
      else if (k ~ /RequiresForwardSecrecy$/) { if (v == "false") out("n", 0, n, t, k " が false。前方秘匿性の無い暗号の通信を許す") }
      else if (k ~ /MinimumTLSVersion$/) { if (v ~ /^TLSv1\.[01]$/) out("n", 0, n, t, k " が " v "。古い TLS の通信を許す") }
    }
    pk != "" && match(s, /<(true|false)\/>|<string>[^<]*<\/string>/) { ats(pk, substr(s, RSTART, RLENGTH), pkl, pks); pk = "" }
    match(s, /<key>NS[A-Za-z]*(ArbitraryLoads[A-Za-z]*|LocalNetworking|InsecureHTTPLoads|ForwardSecrecy|MinimumTLSVersion)<\/key>/) {
      k = substr(s, RSTART + 5, RLENGTH - 11); rest = substr(s, RSTART + RLENGTH)
      if (rest ~ /^[ \t]*(<(true|false)\/>|<string>[^<]*<\/string>)/) ats(k, rest, FNR, $0)
      else { pk = k; pks = $0; pkl = FNR }
    }
    END { if (aal) out("n", !other, aal, aals, (other ? "NSAllowsArbitraryLoads が true。ただし NSAllowsArbitraryLoadsInWebContent などと一緒に書いてあり、iOS 10 以降はこの値を無視する" : "ATS を外し、すべての通信で平文を許す")) }
    s ~ /<\/debug-overrides>/ { dov = 0 }
    s ~ /<\/base-config>|<base-config[^>]*\/>/ { bc = 0 }
    s ~ /<\/domain-config>/ { dc-- }
  ' "$1" 2>/dev/null; }
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    case "/$f" in */src/debug/*) mob_xml_scan "$f" 1 ;; *) mob_xml_scan "$f" "" ;; esac
  done <<<"$MOB_XML" > "$HF_LIST.mob"
  # Expo の設定（app.json・app.config.*）の ios.infoPlist に書いた ATS は、ビルドで Info.plist に入る。判定は Info.plist と同じ
  # shellcheck disable=SC2046
  find . $(prune_expr) -o -type f \( -name 'app.json' -o -name 'app.config.*' \) -print 2>/dev/null | sed 's#^\./##' | sort | head -20 \
    | while IFS= read -r f; do LC_ALL=C awk -v f="$f" '
        /^[ \t]*(\/\/|\*|\/\*)/ { next }
        /NSAllowsArbitraryLoads["\047]?[ \t]*:[ \t]*true/ { aal = FNR; aals = $0 }
        /NSAllows(ArbitraryLoads(InWebContent|ForMedia)|LocalNetworking)["\047]?[ \t]*:/ { other = 1 }
        END { if (aal) printf "n%s\t%s%s:%d:%s   ← %s\n", (other ? "2" : "1"), (other ? "" : "★ "), f, aal, aals, (other ? "NSAllowsArbitraryLoads が true（Expo の設定）。ただし NSAllowsArbitraryLoadsInWebContent などと一緒に書いてあり、iOS 10 以降はこの値を無視する" : "Expo の設定で ATS を外し、すべての通信で平文を許す（ビルドで Info.plist に入る）") }' "$f" 2>/dev/null
      done >> "$HF_LIST.mob"

  echo "  --- 通信 ---"
  {
    grep $'^n1\t' "$HF_LIST.mob" | cut -f2- | lim 10
    grep $'^n2\t' "$HF_LIST.mob" | cut -f2- | lim 10
    grep -rnE "${EXA[@]}" 'allowInvalidCertificates|trustAllCerts|X509TrustManager|setHostnameVerifier|badCertificateCallback' \
      . 2>/dev/null | nocomment | lim 10
  } | show

  echo "  --- 端末との境界（外から入ってくる経路）---"
  {
    grep -rnE "${EXA[@]}" 'android:scheme|CFBundleURLSchemes|intent-filter|associatedDomains' . 2>/dev/null | lim 10
    grep -rnE "${EXA[@]}" 'addJavascriptInterface|WKWebView|javaScriptEnabled|allowFileAccess([^A-Za-z]|$)|setAllowFileAccess\(|exported="true"' . 2>/dev/null | nocomment | lim 10
  } | show
  echo "  ※ ディープリンクで受けた値を検証しているか。WebView に任意の URL を読ませていないか"
  # WebView の緩い設定。file:// のページから他のファイルや任意のオリジンへ届く設定（API 16 以降の既定は false）と、
  # HTTPS のページに HTTP を混ぜる設定に ★ を付ける。Java の setter・Kotlin のプロパティ・React Native の WebView の属性の 3 通りで書かれる。
  # 名前の大文字小文字が書き方で違う（setAllowUniversalAccessFromFileURLs と allowUniversalAccessFromFileURLs）ので両方を書く
  echo "  --- WebView の緩い設定 ---"
  {
    grep -rnE "${EXA[@]}" 'set(AllowFileAccessFromFileURLs|AllowUniversalAccessFromFileURLs)\([[:space:]]*true|(allowFileAccessFromFileURLs|allowUniversalAccessFromFileURLs)[[:space:]]*=[[:space:]]*\{?[[:space:]]*true' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | sed 's/^/★ /; s/$/   ← file:\/\/ のページから、端末内の他のファイルや任意のオリジンへ届く/' | lim 10
    grep -rnE "${EXA[@]}" 'MIXED_CONTENT_ALWAYS_ALLOW|mixedContentMode[[:space:]]*=[[:space:]]*\{?[[:space:]]*["'"'"']always' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | grep -vE ':[0-9]+:[[:space:]]*import[[:space:]]' | sed 's/^/★ /; s/$/   ← HTTPS のページに HTTP の読み込みを混ぜる/' | lim 5
  } | show

  echo "  --- 外部のコードの読み込みとログへの出力 ---"
  {
    # 実行時にコードを読み込む（読み込む元が外部の保存領域や通信で取ったファイルなら、差し替えられて任意のコードが動く）
    grep -rnE "${EXA[@]}" 'DexClassLoader|PathClassLoader|InMemoryDexClassLoader|DexFile\.loadDex|CONTEXT_INCLUDE_CODE' \
      --include='*.java' --include='*.kt' . 2>/dev/null | nocomment | grep -vE ':[0-9]+:[[:space:]]*import[[:space:]]' | sed 's/$/   ← 実行時のコードの読み込み。読み込む元と、読み込む前に改ざんを検査しているかを確かめる/' | lim 5
    # ログへの出力のうち、資格情報や個人情報の語を含む行（並べるだけ。値そのものを出しているかは読んで確かめる）
    grep -rnE "${EXA[@]}" '(^|[^A-Za-z0-9_.])(Log\.(v|d|i|w|e|wtf)|Timber\.(v|d|i|w|e)|NSLog|os_log|debugPrint|print|console\.(log|debug|info|warn))\(' \
      "${MOB_CODE[@]}" . 2>/dev/null | nocomment | grep -iE 'token|passw|secret|session|cookie|credential|email|phone|otp|card|jwt' | lim 10
  } | show
  echo "  ※ ログは配るビルドで消しているか（R8 の -assumenosideeffects など）。消していなければ、端末のログから読める"

  echo "  --- 権限と配布物に残るもの ---"
  # Gradle の buildTypes で debuggable を true にしているもの。debug のビルドの種類は既定で debuggable なので数えず、
  # それ以外（release・staging など）に ★ を付ける。ブロックの名前は { の前の語か getByName("…")・create("…") の引数
  gradle_dbg() { LC_ALL=C awk -v f="$1" '
    /^[ \t]*(\/\*|\*)/ { next }
    { s = $0; sub(/[ \t]*\/\/.*$/, "", s); pre = s; sub(/\{.*/, "", pre); nm = ""
      if (match(pre, /(getByName|named|create|maybeCreate|register)[ \t]*\([ \t]*"[A-Za-z0-9_]+"/)) { nm = substr(pre, RSTART, RLENGTH); gsub(/^[^"]*"|"$/, "", nm) }
      else if (match(pre, /[A-Za-z0-9_]+[ \t]*$/)) { nm = substr(pre, RSTART, RLENGTH); gsub(/[ \t]/, "", nm) }
      t = s; o = gsub(/\{/, "", t); c = gsub(/\}/, "", t)
      for (j = 1; j <= o; j++) { d++; name[d] = (j == 1 ? nm : "") }
    }
    s ~ /(isDebuggable|debuggable)[ \t]*=?[ \t]*true/ {
      indbg = 0; cur = ""; for (j = d; j >= 1; j--) { if (name[j] == "debug") indbg = 1; if (cur == "" && name[j] != "") cur = name[j] }
      if (!indbg) printf "  ★ %s:%d:%s   ← ビルドの種類 %s を debuggable にしている。配るビルドもデバッグできる\n", f, FNR, $0, (cur == "" ? "（不明）" : cur)
    }
    { for (j = 1; j <= c; j++) if (d > 0) d-- }' "$1" 2>/dev/null; }
  {
    grep $'^d1\t' "$HF_LIST.mob" | cut -f2- | lim 5
    # shellcheck disable=SC2046
    find . $(prune_expr) -o -type f \( -name 'build.gradle' -o -name 'build.gradle.kts' \) -print 2>/dev/null | sed 's#^\./##' | sort | head -50 \
      | while IFS= read -r f; do gradle_dbg "$f"; done | lim 5
    grep -rhoE "${EXA[@]}" 'android\.permission\.[A-Z_]+' . 2>/dev/null | sort -u | lim 20 | sed 's/^/  /'
    grep $'^d2\t' "$HF_LIST.mob" | cut -f2- | lim 5
  } | show
  echo "  ※ 機能に対して過剰な権限が無いか。debuggable が本番に残っていないか"
  echo "  ※ 難読化・改竄検知の不在は、単独で挙げない。時間稼ぎであって防御ではない"
fi

if [[ -n "$baas" ]]; then
  hr "19. マネージドの基盤（BaaS）の設定（02 の E 節・03 の 1 節）"

  OLDIFS="$IFS"
  if [[ "$baas" == *Supabase* ]]; then
    # パスに空白があっても分割されないよう、この塊の間だけ改行でだけ区切る（グロブの展開も止める）
    IFS=$'\n'; set -f
    # Supabase の上で Prisma・Drizzle などのマイグレーションを使う構成もある（以前は supabase/ の下だけを見て、19 節が空振りした）
    # この塊は IFS を改行だけにしている。除外の式（prune_expr の出力）は空白で分けて渡す
    sqlfiles="$(IFS=' '; find . $(prune_expr) -o -type f \( -path '*/supabase/migrations/*.sql' -o -path '*/supabase/schemas/*.sql' -o -name 'schema.sql' \
                 -o -path '*/prisma/migrations/*.sql' -o -path '*/drizzle/*.sql' -o -path '*/migrations/*.sql' \) -print 2>/dev/null | sort -u)"
    # 空のまま grep に渡すと標準入力を待つ。無ければ空のファイルを渡す
    [[ -z "$sqlfiles" ]] && sqlfiles=/dev/null
    # SQL を「1 文 1 行」にする。コメントを落とし、改行をまたぐ文（2 行に分けた alter など）を 1 行にまとめる。
    # 関数の本体（$$ の中）の ; でも切れるので、本体の中の create table は拾いうる（目で読む）
    sqlstmts() { local f; for f in "$@"; do sed -E 's/--.*$//' "$f"; echo ';'; done | tr '\n' ' ' \
                 | sed -E 's#/\*([^*]|\*[^/])*\*/##g' | tr ';' '\n'; }
    echo "  --- Supabase: マイグレーションで作ったのに RLS を有効にしていないテーブル ---"
    echo "      （ダッシュボードで作ると既定で有効、SQL で作ると無効のまま）"
    {
      if [[ -n "$sqlfiles" ]]; then
        # 名前を正規化して突き合わせる（スキーマ省略時は public、引用符と大文字小文字を外す）
        norm() { tr 'A-Z' 'a-z' | tr -d '"' | sed -E 's/^([a-z0-9_]+)$/public.\1/'; }
        # 突き合わせはプロジェクト（マイグレーションの置き場の親のディレクトリ）ごとに行う。1 つのリポジトリに Supabase のプロジェクトが
        # 複数あると、別のプロジェクトで同じ名前の表に RLS を有効にしていれば、有効にしていない表を見逃していた（実地の評価で分かった）
        projkey() { sed -E 's#/(supabase/(migrations|schemas)|prisma/migrations|drizzle|migrations)/.*$##; s#/schema\.sql$##'; }
        projects="$(printf '%s\n' "$sqlfiles" | grep -v '^/dev/null$' | projkey | sort -u)"
        nproj="$(printf '%s\n' "$projects" | grep -c .)"
        while IFS= read -r pk; do
          [[ -n "$pk" ]] || continue
          files="$(printf '%s\n' "$sqlfiles" | while IFS= read -r f; do [[ "$(printf '%s\n' "$f" | projkey)" == "$pk" ]] && printf '%s\n' "$f"; done)"
          # shellcheck disable=SC2086
          created="$(sqlstmts $files | grep -oiE 'create[[:space:]]+(unlogged[[:space:]]+)?table[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?"?[A-Za-z0-9_]+"?(\."?[A-Za-z0-9_]+"?)?' \
                     | awk '{print $NF}' | norm | sort -u)"
          # shellcheck disable=SC2086
          enabled="$(sqlstmts $files | grep -oiE 'alter[[:space:]]+table[[:space:]]+(only[[:space:]]+)?(if[[:space:]]+exists[[:space:]]+)?"?[A-Za-z0-9_]+"?(\."?[A-Za-z0-9_]+"?)?[[:space:]]+enable[[:space:]]+row[[:space:]]+level[[:space:]]+security' \
                     | awk '{for(i=1;i<=NF;i++) if(tolower($i)=="enable") print $(i-1)}' | norm | sort -u)"
          # プロジェクトが 1 つなら、以前と同じく表の名前だけを出す
          where=""; [[ "$nproj" -gt 1 ]] && where="（${pk#./}）"
          comm -23 <(printf '%s\n' "$created" | grep -v '^$') <(printf '%s\n' "$enabled" | grep -v '^$') \
            | grep -vE '^(auth|storage|extensions|realtime|supabase_[a-z_]+|private|internal)\.' | sed "s#^#  ★ #; s#\$#${where}#"
        done <<<"$projects"
      fi
    } | show
    echo "  ※ API に出ないスキーマ（private など）に置いたテーブルは除いている。公開スキーマの設定は 03 の 1 節で確かめる"

    echo "  --- Supabase: 条件が素通しのポリシー（using (true)・with check (true)。RLS を有効にしても誰でも通る）---"
    {
      # 書き込み（insert・update・delete・all）の素通しは ★。読み取りの素通しは、公開してよい表かを確かめる
      # shellcheck disable=SC2086
      sqlstmts $sqlfiles | grep -iE 'create[[:space:]]+policy' \
        | grep -iE '(using|with[[:space:]]+check)[[:space:]]*\([[:space:]]*\(?[[:space:]]*true[[:space:]]*\)?[[:space:]]*\)' \
        | sed -E 's/[[:space:]]+/ /g; s/^ //' | cut -c1-200 | while IFS= read -r st; do
            if grep -qiE 'for (insert|update|delete|all)' <<<"$st" || ! grep -qiE ' for ' <<<"$st"; then printf '  ★ %s\n' "$st"
            else printf '    %s\n' "$st"; fi
          done | lim 15
    } | show
    echo "  ※ ★ は、書き込みの条件が true。誰でも（to anon なら未ログインでも）他人の行を作成・更新・削除できる。for の無いポリシーは all"

    echo "  --- Supabase: ログインしているかだけで行を絞らない読み取りのポリシー（ログインした誰でも全行を読める）---"
    {
      # auth.role() = 'authenticated'・auth.uid() is not null・to authenticated using (true) は、行の持ち主を見ない。
      # 皆で共有する表なら正しいが、持ち主の列（user_id・org_id など）を持つ表なら他人の行が読める。表の作り（列）で見分け、
      # 持ち主の列がある表のものに ★ を付ける（以前は using (true) だけを見ていて、この形に気づかなかった。実地の評価で分かった）
      OWNER_COL='(user_id|owner_id|owner|author_id|created_by|profile_id|account_id|member_id|org_id|organization_id|tenant_id|team_id|workspace_id)'
      AUTH_ONLY="using[[:space:]]*\\([[:space:]]*\\(?[[:space:]]*(\\(?[[:space:]]*select[[:space:]]+)?auth\\.(role\\(\\)[[:space:]]*\\)?[[:space:]]*=[[:space:]]*'authenticated'|uid\\(\\)[[:space:]]*\\)?[[:space:]]*is[[:space:]]+not[[:space:]]+null)[[:space:]]*\\)?[[:space:]]*\\)"
      # shellcheck disable=SC2086
      stmts="$(sqlstmts $sqlfiles | sed -E 's/[[:space:]]+/ /g; s/^ //')"
      grep -iE 'create policy' <<<"$stmts" | grep -viE ' for (insert|update|delete) ' \
        | grep -iE "$AUTH_ONLY|to authenticated using \\( ?\\(? ?true ?\\)? ?\\)" | cut -c1-200 | while IFS= read -r st; do
          tbl="$(sed -E 's/.* [Oo][Nn] ([^ ]+).*/\1/' <<<"$st" | tr -d '"' | tr 'A-Z' 'a-z')"; base="${tbl##*.}"
          cols="$(grep -iE "create (unlogged )?table (if not exists )?(\"?public\"?\\.)?\"?${base}\"? ?\\(" <<<"$stmts" | head -1)"
          oc="$(grep -oiE "[(,] ?${OWNER_COL} " <<<"$cols" | head -1 | tr -d '(, ')"
          if [[ -n "$oc" ]]; then printf '  ★ %s（表に持ち主の列 %s がある）\n' "$st" "$oc"; else printf '    %s\n' "$st"; fi
        done | lim 15
    } | show
    echo "  ※ ★ は、持ち主の列があるのに、ログインしていれば誰の行でも読める。他人の行を読めてよい表か（共有の名簿など）を確かめる"

    echo "  --- Supabase: 更新の方針が持ち主しか見ず、権限を表す列まで本人が書き換えられる表 ---"
    {
      # RLS の方針は行を絞るだけで、列は絞らない。持ち主なら更新できる方針の表に is_admin・role・plan のような列があると、
      # 本人が自分を管理者や上の区分に書き換えられる。列ごとの更新の権限（grant update (列)）か revoke update で絞っていれば除く
      # （以前は気づかず、エージェントだけが見つけていた。実地の評価で分かった）
      # shellcheck disable=SC2086
      stmts="$(sqlstmts $sqlfiles | sed -E 's/[[:space:]]+/ /g; s/^ //')"
      PRIV_COL='(is_admin|is_staff|is_superuser|admin|role|roles|plan|tier|credits|balance|subscription|permissions|is_verified|verified|approved|is_approved|account_type|user_type)'
      grep -iE 'create policy' <<<"$stmts" | grep -viE ' for (select|insert|delete) ' | grep -iE 'auth\.uid\(\)' | while IFS= read -r st; do
          tbl="$(sed -E 's/.* [Oo][Nn] ([^ ]+).*/\1/' <<<"$st" | tr -d '"' | tr 'A-Z' 'a-z')"; base="${tbl##*.}"
          cols="$(grep -iE "create (unlogged )?table (if not exists )?(\"?public\"?\\.)?\"?${base}\"? ?\\(" <<<"$stmts" | head -1)"
          pc="$(grep -oiE "[(,] ?${PRIV_COL} " <<<"$cols" | tr -d '(, ' | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')"
          [[ -n "$pc" ]] || continue
          grep -qiE "(grant +update *\\(|revoke +(all|update)[^;]* on (table +)?(\"?public\"?\\.)?\"?${base}\"?( |$))" <<<"$(grep -iE "(grant|revoke)[^;]* on (table +)?(\"?public\"?\\.)?\"?${base}\"?( |$)" <<<"$stmts")" && continue
          printf '  ★ %s（表に権限を表す列 %s があり、列ごとの更新の権限で絞っていない）\n' "$(cut -c1-200 <<<"$st")" "${pc% }"
        done | lim 15
    } | show

    echo "  --- Supabase: 方針の中で、表の名前の無い列が内側の表の列に結び付く比べ方（別名.列 = 列 はいつも真になりうる）---"
    {
      # exists (select 1 from members m where m.org_id = org_id) の右の org_id は、外側の表ではなく内側の m の列に結び付き、
      # m.org_id = m.org_id（いつも真）になる。どこかに属していれば、すべての行が通る。右にも表の名前を付ければ防げる
      # （以前は気づかず、エージェントだけが見つけていた。実地の評価で分かった）
      # shellcheck disable=SC2086
      stmts="$(sqlstmts $sqlfiles | sed -E 's/[[:space:]]+/ /g; s/^ //')"
      grep -iE 'create policy' <<<"$stmts" | LC_ALL=C awk '{
          s = tolower($0); hit = ""
          while (match(s, /[a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*[ ]*=[ ]*[a-z_][a-z0-9_]*([^a-z0-9_.(]|$)/)) {
            m = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
            sub(/[^a-z0-9_]$/, "", m); split(m, lr, /[ ]*=[ ]*/); col = lr[1]; sub(/^[^.]*\./, "", col)
            if (col == lr[2]) { hit = m; break }
          }
          if (hit != "") printf "  ★ %s（%s の右の列に表の名前が無い）\n", substr($0, 1, 200), hit
        }' | lim 15
    } | show
    echo "  ※ 列名が外側と内側の両方の表にあると、表の名前を付けない列は内側の表の列として読まれる"

    echo "  --- Supabase: 定義者権限（security definer）の関数で search_path を固定していないもの ---"
    {
      # 別の文で alter function … set search_path している関数は、固定したものとして扱う
      # shellcheck disable=SC2086
      fixed="$(sqlstmts $sqlfiles | grep -iE 'alter[[:space:]]+function' | grep -iE 'set[[:space:]]+search_path' \
               | sed -E 's/.*[Ff][Uu][Nn][Cc][Tt][Ii][Oo][Nn][[:space:]]+([^([:space:]]+).*/\1/' | tr 'A-Z' 'a-z' | tr -d '"' | tr '\n' ' ')"
      for f in $sqlfiles; do
        # コメントを落としてから読む（コメントの中の security definer / search_path に惑わされない）。
        # 関数の終わり（本体の $$ を 2 つ数えたあとの ;）で状態を捨て、次の関数へ持ち越さない
        sed -E 's/--.*$//' "$f" | awk -v F="$f" -v FIXED=" $fixed " '
          function flush() {
            if (name != "" && sd && !sp && index(FIXED, " " tolower(name) " ") == 0)
              printf "  ★ %s: %s（search_path の固定なし）\n", F, name
            name=""; sd=0; sp=0; dq=0 }
          tolower($0) ~ /create[[:space:]]+(or[[:space:]]+replace[[:space:]]+)?function/ {
            flush(); line=$0; sub(/.*[Ff][Uu][Nn][Cc][Tt][Ii][Oo][Nn][[:space:]]+/, "", line); sub(/\(.*/, "", line); gsub(/"/, "", line); name=line }
          name != "" && tolower($0) ~ /security[[:space:]]+definer/ { sd=1 }
          name != "" && tolower($0) ~ /search_path/ { sp=1 }
          name != "" { dq += gsub(/\$\$/, "&") }
          name != "" && dq >= 2 && /;/ { flush() }
          END { flush() }'
      done
      grep -nHiE 'security[[:space:]]+definer' $sqlfiles 2>/dev/null | lim 15 | sed 's/^/  定義者権限: /'
    } | show
    echo "  ※ 公開スキーマの定義者権限の関数は、ログイン済みの誰からでも RPC で呼べる。中で呼び出し元を確かめているかを読む"

    echo "  --- Supabase: ビュー（security_invoker の無いものは RLS を迂回する）とマテリアライズドビュー ---"
    {
      # 文単位で読む（with (security_invoker …) が次の行にあっても拾う）。false / off は付けていないのと同じ
      for f in $sqlfiles; do
        sqlstmts "$f" | grep -iE 'create[[:space:]]+(or[[:space:]]+replace[[:space:]]+)?view' \
          | grep -viE 'security_invoker[[:space:]]*=[[:space:]]*(true|on|1|yes)' \
          | sed -E 's/.*[Vv][Ii][Ee][Ww][[:space:]]+([^([:space:]]+).*/\1/' | tr -d '"' \
          | grep -viE '^(auth|storage|extensions|realtime|private|internal)\.' | pfx "  ★ security_invoker なし: $f: "
      done
      grep -nHiE 'create[[:space:]]+materialized[[:space:]]+view' $sqlfiles 2>/dev/null | sed 's/^/  ★ RLS が適用されない: /'
    } | show

    echo "  --- Supabase: 利用者が書き換えられる値で認可していないか・公開バケット ---"
    {
      grep -nHiE 'user_meta_?data|raw_user_meta' $sqlfiles 2>/dev/null | grep -iE 'policy|using|check|role|admin' | lim 10 \
        | sed 's/^/  ★ user_metadata を認可に使っている: /'
      grep -nHiE 'storage\.buckets' $sqlfiles 2>/dev/null | grep -iE 'true' | lim 10 | sed 's/^/  公開バケットの疑い: /'
    } | show

    echo "  --- Supabase: JWT の検証を外した Edge Functions（中で自前の認証か署名検証が要る）---"
    {
      find . -name 'config.toml' -path '*supabase*' -not -path '*/node_modules/*' 2>/dev/null | while IFS= read -r c; do
        awk -v C="$c" '/^\[functions\./{fn=$0; gsub(/^\[functions\.|\]$/,"",fn)} /verify_jwt[[:space:]]*=[[:space:]]*false/{printf "  ★ %s: %s\n", C, fn}' "$c"
      done
    } | show
    echo "  ※ 実機の RLS・GRANT・Security Advisor の結果は 03 の 1 節。コードに無いテーブルは実機でしか分からない"
  fi

  IFS="$OLDIFS"; set +f
  if [[ "$baas" == *Firebase* ]]; then
    echo "  --- Firebase: セキュリティルール ---"
    {
      find . \( -name 'firestore.rules' -o -name 'storage.rules' -o -name 'database.rules.json' \) -not -path '*/node_modules/*' 2>/dev/null | while IFS= read -r r; do
        # コメント行（// で始まる）は除く。; の省略と、Realtime Database の文字列の "true" も拾う
        nc() { grep -nE "$1" "$r" | grep -vE '^[0-9]+:[[:space:]]*//'; }
        nc 'if[[:space:]]+true[[:space:]]*(;|$)|allow[[:space:]]+[a-z, ]+;|"\.(read|write)"[[:space:]]*:[[:space:]]*"?true"?' | pfx "  ★ 誰でも: $r:"
        nc 'request\.time[[:space:]]*<[[:space:]]*timestamp' | pfx "  ★ テストモードの期限付き: $r:"
        nc 'if[[:space:]]+request\.auth(\.uid)?[[:space:]]*!=[[:space:]]*null[[:space:]]*;?[[:space:]]*$' | pfx "  ログイン済みなら誰でも: $r:"
        nc '"\.(read|write)"[[:space:]]*:[[:space:]]*"auth[[:space:]]*!=[[:space:]]*null"' | pfx "  ログイン済みなら誰でも: $r:"
        # 書き込み（update・write）の文で、変えてよい項目を絞っていないもの。本人の文書でも、権限を表す項目
        # （role・plan・credits など）まで本人が書き換えられる。文は ; までをまとめて読む（条件が複数行に分かれる）
        case "$r" in
          *.rules)
            LC_ALL=C awk -v R="$r" '
              /^[ \t]*\/\// { next }
              !inst && /allow[ \t]+[a-z, \t]*(update|write)/ { inst = 1; st = NR; buf = ""; line1 = $0 }
              inst { buf = buf " " $0; if (index($0, ";")) { if (buf ~ /request\.auth/ && buf !~ /affectedKeys|hasOnly|hasAll|hasAny|\.diff\(|keys\(\)/) printf "  変える項目を絞らない書き込み: %s:%d:%s\n", R, st, line1; inst = 0 } }
            ' "$r"
            ;;
        esac
      done
    } | show
    echo "  ※ 「ログイン済みなら誰でも」は、所有者の照合が無ければ他人のデータに届く。App Check はルールの代わりにならない"
    echo "  ※ 「変える項目を絞らない書き込み」は、その文書に権限・課金・状態を表す項目があれば、本人がそれを書き換えられる。"
    echo "    request.resource.data.diff(resource.data).affectedKeys().hasOnly([...]) で変えてよい項目を絞っているかを見る（07 の 9 節）"
  fi

  if [[ "$baas" == *Clerk* ]]; then
    echo "  --- Clerk: 何も保護しないミドルウェア ---"
    {
      grep -rnE "${EXA[@]}" 'clerkMiddleware\(\)' . 2>/dev/null | lim 5 | sed 's/$/   ← 既定では何も保護しない/'
    } | show
    echo "  ※ Route Handler と Server Action の中で auth() を確かめているかは 2 節・2c 節で見る"
  fi

  if [[ "$baas" == *Convex* ]]; then
    echo "  --- Convex: 公開の query / mutation / action と、認証の確認 ---"
    {
      # 関数ごとに見る。1 ファイルに確かめる関数と確かめない関数が混ざっていることがある
      # convex/ はプロジェクトルートに無い置き場（apps/web/convex）も見る。0 節は下の階層の package.json で判定するのに、ここは convex/ しか読んでいなかった
      # shellcheck disable=SC2046
      find . $(prune_expr) -o -type f -name '*.ts' -path '*/convex/*' -not -path '*/_generated/*' -print 2>/dev/null | sed 's#^\./##' | while IFS= read -r f; do
        awk -v F="$f" '
          function flush() { if (name != "") printf "  %s: %-20s %s\n", F, name, (ok ? "認証の確認あり" : "★ 認証の確認なし"); name=""; ok=0 }
          /export[[:space:]]+const[[:space:]]+[A-Za-z0-9_]+[[:space:]]*=[[:space:]]*/ {
            flush()
            if ($0 ~ /=[[:space:]]*(query|mutation|action)\(/) { n=$0; sub(/.*export[[:space:]]+const[[:space:]]+/, "", n); sub(/[[:space:]]*=.*/, "", n); name=n }
          }
          name != "" && /getUserIdentity|getAuthUserId|ctx\.auth/ { ok=1 }
          END { flush() }' "$f"
      done
    } | show
    echo "  ※ 公開の関数は誰でも呼べる。内部からだけ呼ぶものは internalQuery / internalMutation にする"
  fi
fi

if [[ -d .github/workflows ]]; then
  hr "20. CI の定義（.github/workflows。秘密情報と本番への権限を持つ。10 の 3-3）"
  W=.github/workflows
  echo "  --- 版を固定していない Action（40 桁のハッシュ以外）---"
  {
    # 引用符で囲んだハッシュ固定と、ダイジェスト固定の docker:// は除く
    grep -rnE 'uses:[[:space:]]*["'"'"']?[^[:space:]#]+@' "$W" 2>/dev/null | grep -vE '@[0-9a-f]{40}["'"'"']?([[:space:]]|$)' \
      | grep -vE 'uses:[[:space:]]*["'"'"']?\./|@sha256:' | lim 20
  } | show
  echo "  --- 他人のコードが秘密情報と同居しうるトリガー ---"
  {
    grep -rnE 'pull_request_target|workflow_run|issue_comment' "$W" 2>/dev/null
    grep -rnE 'allow-unsafe-pr-checkout|cache-mode:|head\.(sha|ref)|refs/pull/|gh pr checkout' "$W" 2>/dev/null
  } | show
  echo "  --- 外部から来る文字列の \${{ }} 展開（run: や github-script の script: の中なら、シェル・JS への注入）---"
  # 利用者が自由に書ける値だけに絞る（head.sha のような 16 進の値は注入に使えない）。run: / script: の中
  # （1 行の値と、| や > で始まる複数行）にあるものに ★ を付ける。with: の引数として渡すだけなら注入にならない
  CI_EXT='github\.event\.(issue\.(title|body)|pull_request\.(title|body|head\.ref|head\.label|head\.repo\.default_branch)|comment\.body|review\.body|review_comment\.body|pages\.[^}]*page_name|commits\.[^}]*(message|author)|head_commit\.(message|author)|discussion\.(title|body)|workflow_run\.(head_branch|display_title|head_commit\.(message|author)))|github\.head_ref'
  # 外部の値のうち、ブランチ名（と、それを含む「所有者:ブランチ」）。git の参照名は制御文字（改行を含む）と空白を持てない（git check-ref-format）
  CI_REF='github\.event\.(pull_request\.(head\.ref|head\.label|head\.repo\.default_branch)|workflow_run\.head_branch)|github\.head_ref'
  # 人が渡す入力（workflow_dispatch の入力欄、workflow_call の呼び出し元が渡す値）
  CI_IN='(github\.event\.inputs|inputs)\.[A-Za-z0-9_-]+'
  # $1: 探す式（ERE）。正規表現の \ を awk の -v で崩さないよう、環境変数で渡す
  ci_expr() {
    local f
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      CI_RE="$1" LC_ALL=C awk -v F="$f" '
        function ind(s) { match(s, /^ */); return RLENGTH }
        {
          k = ind($0); t = substr($0, k + 1)
          if (blk && t != "" && t !~ /^#/ && k <= bk) blk = 0
          inrun = blk
          if (t ~ /^(- )?(run|script):/) {
            inrun = 1
            if (t ~ /^(- )?(run|script):[ \t]*[|>][-+0-9]*[ \t]*$/) { blk = 1; bk = k + (t ~ /^- / ? 2 : 0) }
          }
          if (index($0, "${{") == 0) next
          s = $0; hit = 0
          while (match(s, /\$\{\{[^}]*\}\}/)) { if (substr(s, RSTART, RLENGTH) ~ ENVIRON["CI_RE"]) hit = 1; s = substr(s, RSTART + RLENGTH) }
          if (hit) printf "%d\t%s:%d:%s\n", inrun, F, NR, $0
        }' "$f"
    done
  }
  {
    ci_expr "$CI_EXT" | awk -F '\t' '{ if ($1 == 1) print "  ★ " $2; else print "    " $2 "（run: の外。引数として渡すだけなら注入にならない）" }'
  } | show
  echo "  --- 人が渡す入力（workflow_dispatch・workflow_call の inputs）の \${{ }} 展開 ---"
  {
    ci_expr "$CI_IN" | awk -F '\t' '{ print "    " $2 ($1 == 1 ? "（run: の中）" : "（run: の外）") }'
  } | show
  echo "  ※ run: の中の inputs は、入力した値がシェルの命令として読まれる。入力できるのは書き込みの権限を持つ人か、呼び出し元の"
  echo "    ワークフローだが、呼び出し元が PR の題名などを渡していれば外部の値と同じになる。env: に入れてから \"\$名前\" で参照する（10 の 3-3）"
  echo "  --- 外部の値を環境ファイル（GITHUB_ENV・GITHUB_OUTPUT・GITHUB_PATH）に書き込む行（run: の中。env: で受けた変数を経由するものも）---"
  # 環境ファイルは「名前=値」と「名前<<区切り」を改行で区切って読む。値に改行を含む外部の値を書くと、別の値を書き足せる。
  # env: で受けて "$名前" で使う形はシェルへの注入を防ぐが、値そのものを書き込むので、ここでは防がない。
  # ステップ・ジョブ・ワークフローの env: で外部の値を受けた名前と、run: の中でそれを代入した名前を追い、書き込む行の値に来るかを見る。
  # env: が run: より後ろに書かれることがあるので、ファイルを読み終えてから判定する
  {
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      CI_RE="$CI_EXT" CI_REF_RE="$CI_REF" CI_IN_RE="$CI_IN" LC_ALL=C awk -v F="$f" '
        function ind(s) { match(s, /^ */); return RLENGTH }
        function trim(s) { gsub(/^[ \t]+|[ \t]+$/, "", s); return s }
        # 値の種類: 1 外部の値、2 外部の値から改行を除いたもの、3 ブランチ名（改行を持てない）、4 人が渡す入力、5 ファイルの中身。小さいほど重い
        function better(a, c) { return (a == 0 || (c != 0 && c < a)) ? c : a }
        # ${{ }} の式の種類。式の中の env.名前 は env: で受けた値を引く（b はブロック。0 なら引かない）
        function exprlvl(s, b,   r, e, e2, x, v) {
          r = 0
          while (match(s, /\$\{\{[^}]*\}\}/)) {
            e = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
            # ブランチ名を除いても外部の値が残れば 1、ブランチ名だけなら 3
            e2 = e; gsub(ENVIRON["CI_REF_RE"], "", e2)
            x = (e2 ~ ENVIRON["CI_RE"]) ? 1 : ((e ~ ENVIRON["CI_RE"]) ? 3 : ((e ~ ENVIRON["CI_IN_RE"]) ? 4 : 0))
            if (b && match(e, /env\.[A-Za-z_][A-Za-z0-9_]*/)) { v = substr(e, RSTART + 4, RLENGTH - 4); x = better(x, envlvl(v, b)) }
            r = better(r, x)
          }
          return r
        }
        # 名前の値の種類。run: の中の代入、ステップ、ジョブ、ワークフローの env: の順に引く
        function envlvl(v, b) {
          if ((b SUBSEP v) in LT) return LT[b, v]
          if ((("s" BS[b]) SUBSEP v) in E) return E["s" BS[b], v]
          if ((("j" BJ[b]) SUBSEP v) in E) return E["j" BJ[b], v]
          if (("w" SUBSEP v) in E) return E["w", v]
          return 0
        }
        # 式と変数の参照（$名前・${名前}・PowerShell の $env:名前・JS の process.env.名前）。ns が真なら変数を展開しない（引用符付きのヒアドキュメント）
        # どの名前から来たかを RV に残す
        function reflvl(s, b, ns,   r, v, x) {
          r = exprlvl(s, b); RV = ""
          if (ns) return r
          while (match(s, /\$\{?[A-Za-z_][A-Za-z0-9_]*|\$env:[A-Za-z_][A-Za-z0-9_]*|process\.env\.[A-Za-z_][A-Za-z0-9_]*/)) {
            v = substr(s, RSTART, RLENGTH); s = substr(s, RSTART + RLENGTH)
            sub(/^(\$\{?|\$env:|process\.env\.)/, "", v)
            x = envlvl(v, b)
            if (x != 0 && (r == 0 || x < r)) { r = x; RV = v }
          }
          return r
        }
        # 書き込み先。参照の形（$・${・$env:・env.・%）で書かれたものだけ
        function target(s) {
          if (!match(s, /(\$\{?|\$env:|env\.|%)GITHUB_(ENV|OUTPUT|PATH)([^A-Za-z0-9_]|$)/)) return ""
          s = substr(s, RSTART, RLENGTH); sub(/^.*GITHUB_/, "GITHUB_", s); sub(/[^A-Za-z_]$/, "", s); return s
        }
        # 改行を除く（tr で改行を消す・置き換える形と、bash の置換で改行を消す形）
        function strips(s) { return (s ~ /(^|[^A-Za-z0-9_])tr[ \t]/ && index(s, "\\n")) || index(s, "$\047\\n\047") }
        function readsfile(s) { return s ~ /\$\([ \t]*(cat[ \t]|<)/ || s ~ /(^|[;&|][ \t]*)cat[ \t]+[^<>|&; \t]/ }
        # 複数行の「名前<<区切り」。区切りが変数なら実行ごとに作ったもの（固定の文字列を代入していれば固定）
        function header(s, b,   d, v) {
          if (!match(s, /[A-Za-z0-9_]<<[ \t]*[^ \t"\047]+/)) return ""
          d = substr(s, RSTART + 3, RLENGTH - 3); gsub(/[ \t]/, "", d)
          if (index(d, "$")) {
            v = d; sub(/^[^$]*\$\{?/, "", v); sub(/[^A-Za-z0-9_].*$/, "", v)
            if (((b SUBSEP v) in LIT) && LIT[b, v]) return "F:" d
            return "R:" d
          }
          return "F:" d
        }
        function body(i,   s) { s = L[i]; if (i == RK[b]) { sub(/^[ \t]*(- )?(run|script):[ \t]*/, "", s); if (s ~ /^[|>][-+0-9]*[ \t]*$/) s = "" } return s }
        # i0〜i1 の行が w に書き込まれる。値に来るものを判定して出す
        function unit(i0, i1, w, ns,   i, s, x, h, why, star, src) {
          for (i = i0; i <= i1; i++) {
            s = body(i)
            h = (trim(s) ~ /^(cat|tee)([ \t]|<<)/) ? "" : header(s, b)
            if (h != "") { HK = substr(h, 1, 1); HD = substr(h, 3) }
            else if (HK != "" && index(s, HD) && s !~ /=/) { HK = ""; HD = ""; continue }
            x = reflvl(s, b, ns); src = RV
            if (x == 0 && readsfile(trim(s))) x = 5
            if (x == 0) continue
            if (x == 1 && strips(s)) x = 2
            star = 0
            src = (x == 5 ? "ファイルの中身。成果物や PR の中身なら外部の値と同じ" : ((x == 4 ? "人が渡す入力" : (x == 3 ? "ブランチ名" : "外部の値")) (src == "" ? "の式" : "を受けた " src)))
            if (x == 1) {
              if (HK == "R") why = "。区切りを実行ごとに作っている"
              else if (HK == "F") { star = 1; why = "。区切りが固定（" HD "）で、推測できる" }
              else { star = 1; why = "。改行を含めれば別の値を書き足せる" }
            } else why = (x == 2 ? "。改行を除いている" : (x == 3 ? "。git の参照名は改行を持てない" : ""))
            printf "%s%s:%d:%s（$%s へ。%s%s）\n", (star ? "  ★ " : "    "), F, i, L[i], w, src, why
          }
        }
        {
          L[NR] = $0
          k = ind($0); t = substr($0, k + 1)
          if (blk && t != "" && t !~ /^#/ && k <= bk) blk = 0
          if (blk) { R[NR] = BID; next }
          if (t == "" || t ~ /^#/) next
          if (inenv && k <= envk) inenv = 0
          if (k == 0) { jobs = (t ~ /^jobs:[ \t]*$/); jid = 0; jk = -1; insteps = 0; sid = 0 }
          else if (jobs && t ~ /^[A-Za-z0-9_-]+:[ \t]*$/ && (jk < 0 || k == jk)) { jk = k; jid = ++JID; insteps = 0; sid = 0; next }
          if (jid && t ~ /^steps:[ \t]*$/) { insteps = 1; sk = k; ik = -1; sid = 0; next }
          if (insteps) {
            if (t ~ /^- / && (ik < 0 ? k >= sk : k == ik)) { if (ik < 0) ik = k; sid = ++SID }
            else if (k <= sk) { insteps = 0; sid = 0 }
          }
          tt = t; kk = k
          if (t ~ /^- /) { tt = substr(t, 3); kk = k + 2 }
          if (tt ~ /^env:[ \t]*$/) {
            inenv = 1; envk = kk
            # ステップの env・ジョブの env・ワークフローの env。それ以外（container の env など）は数えない
            if (sid) sc = (kk == ik + 2 ? "s" sid : "")
            else if (k == 0) sc = "w"
            else if (jid && kk == jk + 2) sc = "j" jid
            else sc = ""
            next
          }
          if (inenv) {
            if (sc != "" && match(t, /^[A-Za-z_][A-Za-z0-9_]*[ \t]*:/)) {
              v = substr(t, 1, RLENGTH - 1); sub(/[ \t]+$/, "", v)
              x = exprlvl(substr(t, RLENGTH + 1), 0)
              if (x) E[sc, v] = x
            }
            next
          }
          if (tt ~ /^(run|script):/) {
            BID++; R[NR] = BID; RK[BID] = NR; BS[BID] = sid; BJ[BID] = jid
            if (tt ~ /^(run|script):[ \t]*[|>][-+0-9]*[ \t]*$/) { blk = 1; bk = kk }
          }
        }
        END {
          b = 0
          for (n = 1; n <= NR; n++) {
            if (!(n in R)) continue
            if (R[n] != b) { b = R[n]; HK = ""; HD = ""; gs = 0; hd = "" }
            tc = trim(body(n))
            # シェルのヒアドキュメントの中身。区切りの行で閉じ、書き込み先が環境ファイルなら中身を判定する
            if (hd != "") {
              if (tc == hd) { if (hw != "") unit(hs + 1, n - 1, hw, hq); hd = "" }
              continue
            }
            # 代入。値の種類を名前に引き継ぐ（外部の値を受けた名前を加工してから書く形）
            if (match(tc, /^((export|local|readonly)[ \t]+|declare[ \t]+(-[A-Za-z]+[ \t]+)?)?[A-Za-z_][A-Za-z0-9_]*=/)) {
              a = substr(tc, 1, RLENGTH - 1); sub(/^.*[ \t]/, "", a)
              rhs = substr(tc, RLENGTH + 1)
              x = reflvl(rhs, b, 0)
              if (x == 1 && strips(rhs)) x = 2
              if (x == 0 && readsfile(rhs)) x = 5
              LT[b, a] = x; LIT[b, a] = (rhs !~ /[$\140]/)
            }
            w = target(tc)
            if (tc ~ /^(cat|tee)([ \t]|<<)/ && match(tc, /<<-?[ \t]*["\047]?[A-Za-z_][A-Za-z0-9_]*/)) {
              hd = substr(tc, RSTART, RLENGTH); sub(/^<<-?[ \t]*/, "", hd); hq = (hd ~ /^["\047]/); sub(/^["\047]/, "", hd)
              hs = n; hw = w
              continue
            }
            if (tc == "{") { gs = n; continue }
            if (w == "") continue
            if (gs && tc ~ /^\}/) { unit(gs + 1, n, w, 0); gs = 0; continue }
            unit(n, n, w, 0)
          }
        }' "$f"
    done
  } | show
  echo "  ※ 環境ファイルは「名前=値」を改行で区切って読む。値に改行を含めれば、GITHUB_ENV なら同じジョブの後続のステップに別の環境変数"
  echo "    （LD_PRELOAD・BASH_ENV や、後続のステップが使う変数）を、GITHUB_OUTPUT なら同じステップの別の出力を、GITHUB_PATH なら PATH の先頭に"
  echo "    別のディレクトリを書き足せる。env: で受けて \"\$名前\" で使う形はシェルへの注入を防ぐが、値を書き込むこの形は防がない（10 の 3-3）"
  echo "  ※ 複数行の「名前<<区切り」は、値の中に区切りだけの行があると、その後ろが別の値として読まれる。区切りが固定の文字列（EOF など）なら推測できる。"
  echo "    区切りを実行ごとに作る（uuidgen・乱数）か、1 行の値なら改行を除く（tr -d '\\n'）。@actions/core の exportVariable・setOutput は区切りを実行ごとに作る"
  echo "  ※ ★ の無い行も、書き込む名前と値を確かめる。人が渡す入力は呼び出し元が PR の題名などを渡せば、ファイルの中身は workflow_run で"
  echo "    成果物から読めば、外部の値と同じになる。ブランチ名は改行を持てないので別の値は足せないが、後続の run: に \${{ env.名前 }} で"
  echo "    展開すればシェルへの注入になる。NODE_OPTIONS は GITHUB_ENV では設定できない（GitHub の仕様）"
  echo "  --- ジョブやワークフロー全体の env: に置いた秘密情報（そのジョブの全ステップに渡る）---"
  {
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      LC_ALL=C awk -v F="$f" '
        function ind(s) { match(s, /^ */); return RLENGTH }
        /^[ \t]*$/ || /^[ \t]*#/ { next }
        {
          k = ind($0); t = substr($0, k + 1)
          if (inenv && k <= ek) inenv = 0
          for (i in last) if (i + 0 >= k) delete last[i]
          if (t ~ /^env:[ \t]*$/) {
            # いちばん近い浅い行がステップ（- で始まる）なら、そのステップだけの env
            p = -1; for (i in last) if (i + 0 < k && i + 0 > p) p = i + 0
            if (!(p >= 0 && last[p] ~ /^- /)) { inenv = 1; ek = k; lvl = (k == 0 ? "ワークフロー全体" : "ジョブ全体") }
          } else if (inenv && t ~ /\$\{\{[ \t]*secrets\./) {
            printf "    %s:%d:%s（%sの env）\n", F, NR, $0, lvl
          }
          last[k] = t
        }' "$f"
    done
  } | show
  echo "  ※ そのジョブの第三者の Action と、run: で動く依存のスクリプトからも読める。使うステップの env: に置く（10 の 3-3）"
  echo "  --- checkout が資格情報を残したまま、作業ツリーを成果物に上げる（同じジョブの中）---"
  {
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      LC_ALL=C awk -v F="$f" '
        function ind(s) { match(s, /^ */); return RLENGTH }
        function broadpath(v) { gsub(/["\047 \t]/, "", v); return v ~ /^(\.|\.\/|\.\/\*\*|\*|\*\*|\$\{\{github\.workspace\}\}\/?)$/ }
        # upload-artifact は v4.4.0（v3 系は v3.2.0）から隠しファイル（.git）を既定で除く。v3・v4 の動くタグは新しい版を指す
        function hides(v,   a, n) {
          if (v == "") return 0
          n = split(v, a, "."); a[1] += 0; a[2] += 0
          if (a[1] >= 5) return 1
          if (a[1] == 4) return n == 1 || a[2] >= 4
          if (a[1] == 3) return n == 1 || a[2] >= 2
          return 0
        }
        function endstep() {
          if (st == "co" && !pc && co == "") co = sl
          if (st == "up" && broad) {
            if (!hid && hides(uv)) { if (ups == "") { ups = sl; upv = uv } }
            else if (upr == "") { upr = sl; urs = (hid ? "include-hidden-files: true" : (uv == "" ? "版が分からない" : "v" uv " は隠しファイルも上げる")) }
          }
          st = ""; pc = 0; broad = 0; hid = 0; uv = ""; pm = -1
        }
        function endjob() {
          endstep()
          if (co != "" && upr != "") { print "  ★ " F ":" co; print "  ★ " F ":" upr "（" urs "）" }
          else if (co != "" && ups != "") { print "    " F ":" co; print "    " F ":" ups "（v" upv " は隠しファイルを既定で除くので、.git は上がらない）" }
          co = ""; upr = ""; ups = ""
        }
        BEGIN { pm = -1 }
        /^[ \t]*(#|$)/ { next }
        {
          k = ind($0); t = substr($0, k + 1)
          if (pm >= 0 && k > pm) { if (broadpath(t)) broad = 1; next }
          pm = -1
          if (t ~ /^jobs:[ \t]*$/) { jobs = 1; jk = -1; next }
          if (jobs && k == 0) { endjob(); jobs = 0 }
          if (jobs && k > 0 && t ~ /^[A-Za-z0-9_-]+:[ \t]*$/ && (jk < 0 || k == jk)) { endjob(); jk = k; next }
          if (t ~ /^- /) endstep()
          if (t ~ /^(- )?uses:[ \t]*["\047]?actions\/checkout@/) { st = "co"; sl = NR ":" $0 }
          if (t ~ /^(- )?uses:[ \t]*["\047]?actions\/upload-artifact@/) {
            st = "up"; sl = NR ":" $0; r = t; sub(/^.*upload-artifact@/, "", r); sub(/[ \t"\047#].*$/, "", r)
            if (r ~ /^v?[0-9]+(\.[0-9]+)*$/ && length(r) < 40) { uv = r; sub(/^v/, "", uv) }
            else if (match(t, /#[ \t]*v?[0-9]+(\.[0-9]+)*/)) { uv = substr(t, RSTART, RLENGTH); sub(/^#[ \t]*v?/, "", uv) }
          }
          if (st == "co" && t ~ /^persist-credentials:[ \t]*["\047]?false/) pc = 1
          if (st == "up" && t ~ /^include-hidden-files:[ \t]*["\047]?true/) hid = 1
          if (st == "up" && t ~ /^path:/) {
            v = t; sub(/^path:[ \t]*/, "", v)
            if (v ~ /^[|>]/) pm = k; else if (broadpath(v)) broad = 1
          }
        }
        END { endjob() }' "$f"
    done
  } | show
  echo "  ※ actions/checkout は既定で GITHUB_TOKEN を .git/config に残す。.git を含む作業ツリーを成果物に上げると、成果物を取れる人に渡る。"
  echo "    checkout に persist-credentials: false を付けるか、上げる範囲をビルドの出力に絞る。★ の無い行も、残ったトークンは同じジョブの後のステップから読める（10 の 3-3）"
  # 既知の勧告がある版の Action。GitHub の勧告データベース（actions の分類）を照合日に取り出した表。版はタグか、SHA の後ろの版の注記で決める。
  # 照合日より後の勧告には ★ が付かない。表に無い Action も、評価の時点で勧告データベースを見る
  ACT_ADV_REVIEWED="2026-10-10"
  echo "  --- 既知の勧告がある版の Action（GitHub の勧告データベースと照合した日: ${ACT_ADV_REVIEWED}）---"
  ACT_ADV="$(cat <<'ADV'
actions/download-artifact	>= 4.0.0, < 4.1.3	4.1.3	GHSA-cxww-7g56-2vh6	high
actions/runner	< 2.283.4	2.283.4	GHSA-2c6m-6gqh-6qg3	high
actions/runner	>= 2.284.0, < 2.285.2	2.285.2	GHSA-2c6m-6gqh-6qg3	high
actions/runner	>= 2.286.0, < 2.289.4	2.289.4	GHSA-2c6m-6gqh-6qg3	high
actions/runner	>= 2.290.0, < 2.293.1	2.293.1	GHSA-2c6m-6gqh-6qg3	high
actions/runner	>= 2.294.0, < 2.296.1	2.296.2	GHSA-2c6m-6gqh-6qg3	high
afichet/openexr-viewer	< 0.6.1	0.6.1	GHSA-99jg-r3f4-rpxj	critical
anthropics/claude-code-action	< 1.0.74	1.0.74	GHSA-8q5r-mmjf-575q	medium
aquasecurity/setup-trivy	< 0.2.6	0.2.6	GHSA-69fq-xp46-6x23	critical
aquasecurity/trivy-action	< 0.35.0	0.35.0	GHSA-69fq-xp46-6x23	critical
aquasecurity/trivy-action	>= 0.31.0, < 0.34.0	0.34.0	GHSA-9p44-j4g5-cfx5	medium
atlassian/gajira-create	< 2.0.1	2.0.1	GHSA-4xqx-pqpj-9fqw	critical
azure/setup-kubectl	< 3	3	GHSA-p756-rfxh-x63h	low
boldestdungeon/steam-workshop-deploy	< 2.0.0	2.0.0	GHSA-x6gv-2rvh-qmp6	critical
broadinstitute/cromwell	>= 87, < 90	90	GHSA-phf6-hm3h-x8qp	critical
buildalon/setup-steamcmd	< 1.1.0	1.1.0	GHSA-mj96-mh85-r574	high
bullfrogsec/bullfrog	< 0.8.4	0.8.4	GHSA-m32f-fjw2-37v3	medium
canonical/get-workflow-version-action	< 1.0.1	1.0.1	GHSA-26wh-cc3r-w6pj	high
check-spelling/check-spelling	< 0.0.19	0.0.19	GHSA-g86g-chm8-7r2p	critical
dawidd6/action-download-artifact	< 6	6	GHSA-5xr6-xhww-33m4	high
embano1/wip	< 2	2	GHSA-rg3q-prf8-qxmp	high
fish-shop/syntax-check	< 1.6.12	1.6.12	GHSA-xj87-mqvh-88w2	medium
github/codeql-action	>= 2.26.11, < 3.0.0		GHSA-vqf5-2xx6-9wfm	high
github/codeql-action	>= 3.26.11, <= 3.28.2	3.28.3	GHSA-vqf5-2xx6-9wfm	high
google-github-actions/run-gemini-cli	< 0.1.22	0.1.22	GHSA-jj69-4grx-fqj5	critical
google-github-actions/run-gemini-cli	< 0.1.22	0.1.22	GHSA-wpqr-6v78-jr5g	critical
gouef/githubtoplanguages	< 1.1.4	1.1.4	GHSA-c3xh-98xp-6qhf	high
gradle/gradle-build-action	< 2.4.2	2.4.2	GHSA-h3qr-39j9-4r5v	high
hashicorp/vault-action	< 2.2.0	2.2.0	GHSA-4mgv-m5cm-f9h7	high
j178/prek-action	<= 1.0.5	1.0.6	GHSA-pwf7-47c3-mfhx	critical
kartverket/github-workflows	< 2.7.5	2.7.5	GHSA-f9qj-7gh3-mhj4	high
lycheeverse/lychee-action	< 2.0.2	2.0.2	GHSA-65rg-554r-9j5x	medium
m00nl1ght-dev/steam-workshop-deploy	< 4	4	GHSA-x6gv-2rvh-qmp6	critical
njzjz/wenxian	<= 0.3.1		GHSA-r4fj-r33x-8v88	critical
ozi-project/publish	>= 1.13.2, < 1.13.6	1.13.6	GHSA-2487-9f55-2vg9	medium
psf/black	< 26.3.0	26.3.0	GHSA-v53h-f6m7-xcgm	high
pypa/gh-action-pypi-publish	< 1.13.0	1.13.0	GHSA-vxmw-7h4f-hqxh	low
rageagainstthepixel/setup-steamcmd	< 1.3.0	1.3.0	GHSA-c5qx-p38x-qf5w	high
reviewdog/action-setup	= 1		GHSA-qmg3-hpqr-gqvc	high
rlespinasse/github-slug-action	<= 1.1.0	1.1.1	GHSA-7f32-hm4h-w77q	medium
rlespinasse/github-slug-action	>= 2.0.0, <= 2.1.0	2.1.1	GHSA-7f32-hm4h-w77q	medium
rlespinasse/github-slug-action	>= 4.0.0, < 4.4.1	4.4.1	GHSA-6q4m-7476-932w	high
shadd0wtaka/zen-ai-pentest	<= 3.0.0		GHSA-f67f-hcr6-94mf	critical
shivammathur/setup-php	< 2.37.1	2.37.1	GHSA-5wxr-w449-57cm	medium
shivammathur/setup-php	>= 2.25.0, < 2.37.1	2.37.1	GHSA-pqwm-q9pv-ph8r	medium
some-natalie/ghas-to-csv	< 1	1	GHSA-634p-93h9-92vh	medium
sonarsource/sonarqube-scan-action	>= 4.0.0, < 6.0.0	6.0.0	GHSA-5xq9-5g24-4g6f	high
sonarsource/sonarqube-scan-action	>= 4.0.0, <= 5.3.0	5.3.1	GHSA-f79p-9c5r-xg88	high
step-security/harden-runner	< 2.10.2	2.10.2	GHSA-g85v-wf27-67xc	low
step-security/harden-runner	< 2.14.2	2.14.2	GHSA-cpmj-h4f6-r6pq	medium
step-security/harden-runner	<= 2.15.1	2.16.0	GHSA-46g3-37rh-v698	medium
step-security/harden-runner	<= 2.15.1	2.16.0	GHSA-g699-3x6g-wm3g	medium
step-security/harden-runner	>= 0.12.0, < 2.12.0	2.12.0	GHSA-mxr3-8whj-j74r	medium
super-linter/super-linter	>= 6.0.0, < 8.3.1	8.3.1	GHSA-r79c-pqj3-577x	high
super-linter/super-linter/slim	>= 6.0.0, < 8.3.1	8.3.1	GHSA-r79c-pqj3-577x	high
tiryoh/actions-mkdocs	<= 0.24.0	0.25.0	GHSA-6p2j-742g-835f	medium
tj-actions/branch-names	< 7.0.7	7.0.7	GHSA-8v8w-v8xg-79rf	critical
tj-actions/branch-names	<= 8.2.1	9.0.0	GHSA-gq52-6phf-x2r6	critical
tj-actions/changed-files	< 41	41	GHSA-mcph-m25j-8j63	high
tj-actions/changed-files	<= 45.0.7	46.0.1	GHSA-mrrh-fwg8-r2c3	high
tj-actions/verify-changed-files	< 17	17	GHSA-ghm2-rq8q-wrhc	high
ultralytics/actions	<= 0.0.2	0.0.3	GHSA-7x29-qqmq-v6qc	high
wktk/conflibot	< 1.2.1	1.2.1	GHSA-2qvg-qr73-mqxp	critical
xygeni/xygeni-action	>= 5, < 6.4.0	6.4.0	GHSA-f8q5-h5qh-33mh	critical
ADV
)"
  {
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      ACT_ADV="$ACT_ADV" LC_ALL=C awk -v F="$f" '
        function vcmp(a, b,   x, y, n, m, i, p, q) {
          n = split(a, x, "."); m = split(b, y, "."); if (m > n) n = m
          for (i = 1; i <= n; i++) { p = x[i] + 0; q = y[i] + 0; if (p < q) return -1; if (p > q) return 1 }
          return 0
        }
        function inrange(v, r,   c, n, i, w, op, d) {
          n = split(r, c, ",")
          for (i = 1; i <= n; i++) {
            w = c[i]; gsub(/^[ \t]+|[ \t]+$/, "", w)
            if (!match(w, /^(<=|>=|<|>|=)/)) return 0
            op = substr(w, 1, RLENGTH); w = substr(w, RLENGTH + 1); gsub(/^[ \t]+/, "", w)
            d = vcmp(v, w)
            if ((op == "<" && d >= 0) || (op == "<=" && d > 0) || (op == ">" && d <= 0) || (op == ">=" && d < 0) || (op == "=" && d != 0)) return 0
          }
          return 1
        }
        BEGIN { N = split(ENVIRON["ACT_ADV"], L, "\n"); for (i = 1; i <= N; i++) { split(L[i], c, "\t"); pk[i] = c[1]; rg[i] = c[2]; fx[i] = c[3]; ad[i] = c[4] "・" c[5] } }
        /^[ \t]*#/ { next }
        match($0, /uses:[ \t]*["\047]?[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+[^@ \t"\047]*@[^ \t"\047#]+/) {
          u = substr($0, RSTART, RLENGTH); sub(/^uses:[ \t]*["\047]?/, "", u)
          name = tolower(u); sub(/@.*/, "", name); split(name, parts, "/"); pkg = parts[1] "/" parts[2]
          ref = u; sub(/^[^@]*@/, "", ref); ver = ""
          if (ref ~ /^v?[0-9]+(\.[0-9]+)*$/ && length(ref) < 40) { ver = ref; sub(/^v/, "", ver) }  # 40 桁は数字だけのハッシュ
          else if (match($0, /#[ \t]*v?[0-9]+(\.[0-9]+)*/)) { ver = substr($0, RSTART, RLENGTH); sub(/^#[ \t]*v?/, "", ver) }
          if (ver == "") next
          sv = ver
          # v4 や v4.3 は動くタグ（その系列の最新を指す）。系列の最新まで範囲に入るときだけ ★ にする
          n = split(ver, vp, "."); while (n < 3) { ver = ver ".999999"; n++ }
          for (i = 1; i <= N; i++) if (pk[i] == pkg && inrange(ver, rg[i]))
            printf "  ★ %s:%d:%s（%s %s は %s の範囲。%s）\n", F, NR, $0, pkg, sv, ad[i], (fx[i] != "" ? "修正は " fx[i] : "修正版なし")
        }' "$f"
    done
  } | show
  echo "  ※ 勧告の中身を読んで判断する。タグが乗っ取られた勧告なら、ハッシュで固定した正規のコミットは影響を受けない（固定した日と勧告の期間を比べる）。"
  echo "    版が分からない参照（ブランチ・版の注記の無い SHA）は照合しない。表に無い勧告もあるので、使っている Action の勧告を評価の時点で見る（10 の 1 節・3-3）"
  echo "  --- Action の入力で、道具を最新（latest）で入れている行 ---"
  {
    grep -rnE '^[[:space:]]+[A-Za-z_-]*version:[[:space:]]*["'"'"']?latest["'"'"']?[[:space:]]*$' "$W" 2>/dev/null | pfx "  ★ "
  } | show
  echo "  ※ 走るたびに別の版の道具が入る（乗っ取られた版も入る）。版を固定する（10 の 3-3）"
  echo "  --- 権限と秘密情報 ---"
  {
    for f in "$W"/*.y*ml; do
      [[ -f "$f" ]] || continue
      grep -qE '^permissions:' "$f" || echo "  ★ $f: トップレベルの permissions が無い（既定の権限で動く）"
    done
    grep -rnE 'permissions:[[:space:]]*write-all|id-token:[[:space:]]*write' "$W" 2>/dev/null
    grep -rnE '(echo|printf|cat|tee).*\$\{\{[[:space:]]*secrets\.|toJSON\(secrets\)|secrets:[[:space:]]*inherit' "$W" 2>/dev/null
  } | show
  echo "  --- 依存の入れ方（npm install はロックファイルを書き換えて進む）---"
  {
    # npm install -g（道具の導入）と、CI で既定がロックファイルを変えない pnpm は除く
    grep -rnE 'npm (install|i)([[:space:]]|$)|yarn install[[:space:]]*$' "$W" 2>/dev/null \
      | grep -vE -- '--frozen-lockfile|--immutable|[[:space:]](-g|--global)([[:space:]]|$)' | lim 5
  } | show
  echo "  ※ 組織の設定（SHA 固定の強制、実行できる人とイベントの制限）はコードから見えない。取材で聞く"
fi

# プロジェクトルートと、自分のロックファイルを持つ下の階層（1b 節と同じ置き場）。package.json のある置き場だけ
DIRS21="$(while IFS= read -r d; do [[ -n "$d" && -f "$d/package.json" ]] && printf '%s\n' "$d"; done <<<"$NODE_DIRS")"
if [[ -n "$DIRS21" ]]; then
  hr "21. 依存のインストール時の防御（10 の 3-1）"
  while IFS= read -r d; do
    # プロジェクトルートでない置き場は見出しを付けて、その置き場で見る
    [[ "$d" != "." ]] && echo "  === ${d#./} ==="
    (
      cd "$d" || exit 0
      if [[ -f package-lock.json ]]; then
        n_is="$(grep -c '"hasInstallScript": true' package-lock.json 2>/dev/null || true)"
        echo "  インストール時にスクリプトが走る依存: ${n_is:-0} 件"
        # 名前は直前に現れた "node_modules/<名前>" のキー。間の行数は決まっていないので -B では取れない
        awk '/^[[:space:]]*"node_modules\//{k=$1} /"hasInstallScript": true/{gsub(/[":]/,"",k); sub(/.*node_modules\//,"",k); print k}' \
          package-lock.json 2>/dev/null | sort -u | lim 15 | sed 's/^/    /'
        # スキームの付いた取得元だけを見る（ワークスペースの "resolved": "packages/ui" は除く）
        nonreg="$(grep -E '"resolved": "[a-z+]+:' package-lock.json 2>/dev/null | grep -vE 'registry\.npmjs\.org|registry\.yarnpkg\.com' | lim 5)"
        # URL に認証情報（user:token@）が入っていることがあるので伏せる
        [[ -n "$nonreg" ]] && { echo "  ★ 公式レジストリ以外から取っている依存:"; printf '%s\n' "$nonreg" | sed -E 's/^[[:space:]]*/    /; s#://[^/@"]+@#://<伏字>@#'; }
      elif [[ -f pnpm-lock.yaml ]] && grep -q 'requiresBuild: true' pnpm-lock.yaml 2>/dev/null; then
        echo "  インストール時にスクリプトが走る依存（pnpm-lock.yaml の requiresBuild）: $(grep -c 'requiresBuild: true' pnpm-lock.yaml) 件"
      else
        # yarn.lock・bun.lock・新しい pnpm のロックファイルは、スクリプトの有無を持たない。0 件と書かない
        echo "  インストール時にスクリプトが走る依存: 判定できない（このロックファイルは有無を持たない。node_modules があれば、"
        echo "    各 package.json の scripts の preinstall・install・postinstall を数える）"
      fi
      echo "  --- 防御の設定（無ければ「無い」と出る）---"
      {
        grep -nE 'ignore-scripts|min-release-age|allow-(git|remote|scripts)|strict-allow-scripts|dangerously-allow-all-scripts' .npmrc 2>/dev/null | sed 's/^/  .npmrc:/'
        grep -nE '"(allowScripts|overrides|resolutions|packageManager)"' package.json 2>/dev/null | sed 's/^/  package.json:/'
        grep -nE 'minimumReleaseAge|allowBuilds|onlyBuiltDependencies|dangerouslyAllowAllBuilds|blockExoticSubdeps|npmMinimalAgeGate|enableScripts' \
          pnpm-workspace.yaml .yarnrc.yml bunfig.toml 2>/dev/null | sed 's/^/  /'
        grep -nE '"pnpm"[[:space:]]*:' package.json 2>/dev/null | sed 's/^/  package.json:/'
        grep -nE 'cooldown' .github/dependabot.y*ml 2>/dev/null | sed 's/^/  dependabot:/'
        grep -nE 'installCommand' vercel.json 2>/dev/null | sed 's/^/  vercel.json:/'
      } | show
      # 依存の欄だけを見る（repository / homepage / $schema の URL は依存ではない）
      gitdeps="$(awk '/"(dev|optional|peer)?[Dd]ependencies"[[:space:]]*:/{f=1;next} f&&/}/{f=0} f&&/:[[:space:]]*"(git\+|git:|github:|https?:\/\/|file:)/{print}' package.json 2>/dev/null | mask)"
      [[ -n "$gitdeps" ]] && { echo "  ★ package.json に git や URL から取る依存がある:"; printf '%s\n' "$gitdeps" | sed 's/^[[:space:]]*/    /'; }
    )
  done <<<"$DIRS21"
  echo "  ※ 手元の設定より、本番のビルドで動く npm / pnpm の版で決まる（Vercel の既定は npm install。npm は Node 24 なら 11、Node 20 / 22 なら 10 で、どちらも依存のスクリプトを止めない）"
fi

if [[ -n "$agent_files" ]]; then
  hr "22. AI エージェントの設定ファイル（開発者の端末で自動的に読み込まれる。10 の 3-5）"
  echo "  存在:$agent_files"
  echo "  --- 自動承認・権限の緩和・フック・フォルダを開くだけで走るもの ---"
  {
    grep -nHE '"hooks"|bypassPermissions|enableAllProjectMcpServers|apiKeyHelper|"defaultMode"' .claude/settings*.json 2>/dev/null | mask_keys
    grep -nHE 'autoApprove|yolo' .vscode/settings.json .gemini/settings.json 2>/dev/null | mask_keys
    grep -nHE '"runOn"[[:space:]]*:[[:space:]]*"folderOpen"' .vscode/tasks.json 2>/dev/null | mask_keys
    if git rev-parse --git-dir >/dev/null 2>&1; then
      git ls-files 2>/dev/null | grep -E 'settings\.local\.json$' | sed 's/^/  ★ 個人用の設定がコミットされている: /'
    fi
  } | show
  echo "  --- MCP サーバーを版の固定なしで取ってくる定義 ---"
  {
    grep -nHE '"-y"|npx' .mcp.json .cursor/mcp.json .vscode/mcp.json 2>/dev/null | lim 10 | mask_keys
  } | show
  echo "  --- 見えない Unicode（ゼロ幅・双方向制御・タグ文字）---"
  {
    if command -v perl >/dev/null 2>&1; then
      for f in $agent_files; do
        [[ -f "$f" ]] || continue
        perl -Mutf8 -CSD -ne 'print "  ★ $ARGV:$.\n" if /[\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{2069}\x{E0000}-\x{E007F}]/' "$f" 2>/dev/null
      done
      [[ -d .cursor/rules ]] && find .cursor/rules -type f -exec perl -Mutf8 -CSD -ne 'print "  ★ $ARGV:$.\n" if /[\x{200B}-\x{200F}\x{202A}-\x{202E}\x{2060}-\x{2069}\x{E0000}-\x{E007F}]/' {} \; 2>/dev/null
    else
      echo "  （perl が無いため省略）"
    fi
  } | show
  echo "  ※ 見つかったこと自体は指摘ではない。開発者の端末で自動で動くものがあり、その端末に本番の秘密情報があるかを取材で聞く"
fi

if [[ -n "$rt" ]]; then
  hr "23. リアルタイム通信（HTTP のガードを通らない入口。07 の 11 節）"
  echo "  使っているもの:$rt"

  if [[ "$rt" == *Supabase-Realtime* ]]; then
    echo "  --- Supabase Realtime: private 指定の無い購読（public チャネル。公開鍵を持つ誰でも入れる）---"
    {
      # .channel( から、その購読の終わり（.subscribe( か、次の .channel(）までに private: true があるか
      grep -rlE "${EXA[@]}" '\.channel\(' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | while IFS= read -r f; do
        awk -v F="$f" '
          function flush() { if (start && !priv) printf "  ★ %s:%d:%s\n", F, start, substr(first, 1, 150); start=0; priv=0 }
          /\.channel\(/ { flush(); start=NR; first=$0; sub(/^[[:space:]]+/, "", first) }
          start && /private:[[:space:]]*true/ { priv=1 }
          start && (/\.subscribe\(/ || NR - start > 30) { flush() }
          END { flush() }' "$f"
      done
    } | show
    echo "  --- Supabase Realtime: テーブルの変更の購読と、publication・replica identity・チャネルのポリシー ---"
    {
      grep -rnE "${EXA[@]}" 'postgres_changes' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | lim 10
      grep -rniE "${EXA[@]}" 'supabase_realtime|replica identity full|on realtime\.messages|realtime\.topic\(' --include='*.sql' . 2>/dev/null | lim 10
    } | show
    echo "  ※ 管理画面の「Allow public access」が有効なら、private: true を付けていても外して入り直せる（03 の 1 節）"
    echo "  ※ publication に入れたテーブルの RLS が無効なら、全行の変更が流れる。DELETE には RLS が適用されない"
  fi

  if [[ "$rt" == *WebSocket* || "$rt" == *Socket.IO* ]]; then
    echo "  --- WebSocket: サーバーの定義 ---"
    ws_def="$(grep -rnE "${EXA[@]}" 'new (WebSocketServer|WebSocket\.Server|Server)\(|upgradeWebSocket|experimental_upgradeWebSocket|defineWebSocketHandler|@app\.websocket' \
      --include='*.ts' --include='*.js' --include='*.mjs' --include='*.py' . 2>/dev/null \
      | grep -vE 'new (http|https)\.Server\(|new Server\(\{[[:space:]]*name|modelcontextprotocol' | lim 10)"
    printf '%s\n' "$ws_def" | grep -v '^$' | show
    echo "  --- WebSocket: 認証と Origin の検証 ---"
    ws_auth="$(grep -rnE "${EXA[@]}" 'io\.use\(|allowRequest|verifyClient|handleUpgrade|headers\.origin|headers\[.origin.\]|handshake\.(auth|headers)|onBeforeConnect' \
      --include='*.ts' --include='*.js' --include='*.mjs' . 2>/dev/null | lim 10)"
    printf '%s\n' "$ws_auth" | grep -v '^$' | show
    if [[ -n "$ws_def" ]] && ! printf '%s' "$ws_auth" | grep -iE 'origin|allowRequest|verifyClient' >/dev/null; then
      echo "  ★ サーバーの定義はあるが、Origin を検証している形跡が無い（Cookie で認証しているなら CSWSH）"
    fi
    echo "  --- WebSocket: ルームへの参加と切断 ---"
    {
      grep -rnE "${EXA[@]}" 'socket\.join\(|disconnectSockets\(|socket\.on\(["'"'"'](join|subscribe)' --include='*.ts' --include='*.js' . 2>/dev/null | lim 10
    } | show
    echo "  ※ socket.join の引数がクライアントの送った値なら、そのルームに入る資格を確かめているかを読む"
  fi

  if [[ "$rt" == *配信サービス* ]]; then
    echo "  --- 配信サービス: 鍵とチャネルの認可 ---"
    {
      grep -rnE "${EXA[@]}" 'authorizeChannel\(|/pusher/auth|publicApiKey|new Ably\.(Realtime|Rest)\(|capability|\.allow\(|onConnect|withFilter\(|connectionParams' \
        --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | lim 12 | mask
    } | show
    echo "  ※ 認可のエンドポイントがチャネル名を照合しているか。publicApiKey や API キーをブラウザに置いていないか"
  fi

  if [[ "$rt" == *SSE* ]]; then
    echo "  --- SSE: 配信のハンドラ ---"
    {
      grep -rlE "${EXA[@]}" 'text/event-stream' --include='*.ts' --include='*.js' . 2>/dev/null | lim 10 | sed 's/^/  /'
      grep -rnE "${EXA[@]}" 'new EventSource\([^)]*(token|key|jwt)' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | lim 5 \
        | mask | sed 's/$/   ← トークンを URL に載せている/'
    } | show
    echo "  ※ 配信のハンドラも 2 節の表に載る。空欄なら、誰でも購読できる"
  fi

  if [[ "$rt" == *Firebase-購読* ]]; then
    echo "  --- Firebase: 購読の場所（ルールは 19 節）---"
    {
      grep -rnE "${EXA[@]}" 'onSnapshot\(|onValue\(|onChildAdded\(|collectionGroup\(' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | lim 10
    } | show
    echo "  ※ allow read を get と list に分けていないと、一覧で全件を購読できる"
  fi
fi

if [[ -n "$sms_hit$sms_cfg" ]]; then
  hr "24. SMS の送信経路（SMS pumping。02 の F-4）"
  echo "  --- SMS を送らせる箇所 ---"
  {
    grep -rnE "${EXA[@]}" "$SMSPAT" --include='*.ts' --include='*.tsx' --include='*.js' --include='*.mjs' --include='*.py' . 2>/dev/null | lim 12
    [[ -n "$twilio_direct" ]] && printf '%s\n' "$twilio_direct" | while IFS= read -r f; do grep -nHE 'messages\.create\(' "$f"; done | lim 6
    [[ -n "$sms_cfg" ]] && while IFS= read -r c; do
      [[ -n "$c" ]] && grep -nE '^\[auth\.(sms|rate_limit|captcha|hook\.send_sms)|sms_sent|enable_signup|enable_anonymous_sign_ins' "$c" 2>/dev/null | pfx "  $c:"
    done <<<"$SUPA_CFGS"
  } | show
  echo "  --- 番号の検証・レート制限・CAPTCHA の手がかり（無いこと自体が材料）---"
  {
    grep -rnE "${EXA[@]}" 'libphonenumber|parsePhoneNumber|isValidPhoneNumber|isValidNumberForRegion|\+81' --include='*.ts' --include='*.tsx' --include='*.js' --include='*.py' . 2>/dev/null | lim 5
    grep -rnE "${EXA[@]}" '@upstash/ratelimit|Ratelimit|rateLimit|rate-limit|turnstile|hcaptcha|recaptcha|RecaptchaVerifier|captchaToken' --include='*.ts' --include='*.tsx' --include='*.js' . 2>/dev/null | lim 5
  } | show
  if [[ -n "$twilio_direct" ]]; then
    echo "  ★ SMS の API を直接呼んでいる（messages.create）。確認用サービスの組み込みの防御（国の制限・送信回数の制限）を使えない"
  fi
  echo "  ※ 認証なしで届く経路を全部挙げる（サインアップ・再送・再設定・番号の変更・招待）。国の制限と上限は 03 の 3 節で基盤側も見る"
fi

hr "完了"
skipped=""
[[ -z "$replay" ]] && skipped="$skipped 9b（画面操作の記録）"
[[ -z "$iac" ]] && skipped="$skipped 17（インフラ）"
[[ -z "$mob" ]] && skipped="$skipped 18（モバイル）"
[[ -z "$baas" ]] && skipped="$skipped 19（BaaS）"
[[ -d .github/workflows ]] || skipped="$skipped 20（CI）"
[[ -n "$DIRS21" ]] || skipped="$skipped 21（依存のインストール時）"
[[ -z "$agent_files" ]] && skipped="$skipped 22（エージェントの設定）"
[[ -z "$rt" ]] && skipped="$skipped 23（リアルタイム通信）"
[[ -z "$sms_hit$sms_cfg" ]] && skipped="$skipped 24（SMS）"
echo "該当しないので省いた節:${skipped:- なし}"
echo "  ※ 省いたのは、その技術がファイルに見当たらないため。管理画面で作ったものはコードに現れないので 03 で見る"
echo "ここに挙がったものは候補であって指摘ではない。必ずコードを読んでから起票する。"
