#!/usr/bin/env node
// browser_probe.mjs — ブラウザで実際に読み込んで、curl では見えないものを取る（読み取り専用）
//
//   使い方: node browser_probe.mjs [--after-consent] <https://example.com> [追加パス...]
//
// 取得するもの:
//   1. 同意前の第三者送信（Cookie を持たない素の訪問で、どこへ何が飛ぶか）と、
//      リアルタイム通信（WebSocket）の接続先
//   2. Cookie の属性（HttpOnly / Secure / SameSite / Domain / Path）
//   3. localStorage / sessionStorage に置かれたキーの名前（値は取得しない）
//   4. CSP の実効性（ヘッダと <meta> の両方。実際に適用される指令で判定し、Report-Only か、違反の発生も見る）
//   5. 認証後の画面に関わるキャッシュヘッダ
//
// 対象システムの状態は変えない。GET のみで、フォームの送信もクリックもしない。
// 同意バナーには触れないため、「同意前の状態」がそのまま観測できる。
// --after-consent を付けたときだけ、最後に別の素の訪問を開き、同意のボタンを 1 回押して、そのあとに増えた第三者送信を並べる
// （公表している送信先の一覧と突き合わせるため。同意の記録が相手の側に 1 件残りうるので、既定では押さない）。
//
// 依存: Node.js 20 以降と Playwright（1.63）。**評価対象のリポジトリには入れない**
// （package.json と lock を書き換えてしまう）。導入の手順は INSTALL を参照。

import { pathToFileURL } from "node:url";
import { createRequire } from "node:module";
import { realpathSync } from "node:fs";

const PW_VERSION = "1.63.0";
const NODE_MIN = 20;

// 評価対象を汚さない導入手順。スキルの外の作業用ディレクトリに版を固定して入れ、NODE_PATH で渡す。
// import() は NODE_PATH を見ないが、このスクリプトは見つからなければ require でも探す。
const INSTALL = [
  "評価対象のリポジトリでは npm install しない（package.json と lock を書き換えてしまう）。",
  "スキルの外の作業用ディレクトリに、版を固定して入れる:",
  "",
  `  npm i --prefix "$HOME/.cache/wsa-playwright" playwright@${PW_VERSION}`,
  `  npx -y playwright@${PW_VERSION} install chromium`,
  `  NODE_PATH="$HOME/.cache/wsa-playwright/node_modules" node <このスクリプト> <URL>`,
];

// 計測・広告の既知の送信先。「ラベル, ホスト名の正規表現」。
// **recon.sh の TAGS と同じ内容に揃える**（tests/run.sh が一致を検査する）。
// ホスト名の末尾で照合する。端の指定が無いと hotjar.com.attacker.example にもラベルが付く。
// ホスト名は各社の公式の CSP の設定例・送信先の一覧で確かめたもの（2026-09）。
// Microsoft 広告・LINE Tag・KARTE・Yahoo! タグマネージャー・New Relic・Mixpanel・Amplitude・Segment・HubSpot は
// 2026-09 に足した。配信元と送信先のホスト名は各社の案内と公開の資料で確かめた範囲で書いている。
export const TAG_SOURCES = [
  ["Google タグマネージャ", "(^|\\.)googletagmanager\\.com$"],
  ["Google アナリティクス", "(^|\\.)(google-analytics\\.com|analytics\\.google\\.com)$"],
  ["Google 広告", "(^|\\.)(googlesyndication\\.com|doubleclick\\.net|googleadservices\\.com)$"],
  ["Meta ピクセル", "(^|\\.)connect\\.facebook\\.net$|^www\\.facebook\\.com$"],
  ["Microsoft Clarity", "(^|\\.)clarity\\.ms$|^c\\.bing\\.com$"],
  ["Hotjar", "(^|\\.)hotjar\\.(com|io)$"],
  ["TikTok ピクセル", "^analytics\\.tiktok\\.com$"],
  ["LinkedIn Insight", "^snap\\.licdn\\.com$|^px\\.ads\\.linkedin\\.com$"],
  ["X 広告", "^static\\.ads-twitter\\.com$"],
  ["Yahoo! 広告", "^s\\.yimg\\.jp$"],
  ["Yahoo! タグマネージャー", "^s\\.yjtag\\.jp$|^yjtag\\.yahoo\\.co\\.jp$"],
  ["Microsoft 広告", "^bat\\.bing\\.com$"],
  ["LINE Tag", "^tr\\.line\\.me$|^d\\.line-scdn\\.net$"],
  ["KARTE", "(^|\\.)karte\\.io$"],
  ["Sentry", "(^|\\.)(sentry\\.io|sentry-cdn\\.com)$"],
  ["Intercom", "(^|\\.)intercom\\.io$"],
  ["LogRocket", "(^|\\.)(logrocket\\.(io|com)|lr-ingest\\.(io|com)|lr-in\\.com|lr-in-prod\\.com|ingest-lr\\.com|lr-intake\\.com|intake-lr\\.com|logr-ingest\\.com|lrkt-in\\.com|lgrckt-in\\.com|logr-in\\.com)$"],
  ["FullStory", "(^|\\.)fullstory\\.com$"],
  ["PostHog", "(^|\\.)posthog\\.com$"],
  ["Datadog RUM", "(^|\\.)browser-intake-([a-z0-9]+-)?(datadoghq\\.(com|eu)|ddog-gov\\.com)$|^www\\.datadoghq-browser-agent\\.com$"],
  ["Mouseflow", "(^|\\.)mouseflow\\.com$"],
  ["New Relic Browser", "^js-agent\\.newrelic\\.com$|(^|\\.)nr-data\\.net$"],
  ["Mixpanel", "(^|\\.)(mixpanel\\.com|mxpnl\\.com)$"],
  ["Amplitude", "(^|\\.)amplitude\\.com$"],
  ["Segment", "^(cdn|api)\\.segment\\.(com|io)$"],
  ["HubSpot", "(^|\\.)(hs-scripts\\.com|hs-analytics\\.net)$|^track\\.hubspot\\.com$"],
];
// ラベル付けを単体で検査できるよう export している。形は [正規表現, ラベル]。
export const TAGS = TAG_SOURCES.map(([label, re]) => [new RegExp(re), label]);

// 外部の同意管理サービス（CMP）の配信元。同意の前に読み込むのが正常なので、計測・広告の送信と分けて名前を付ける
export const CMP = [
  [/(^|\.)(cookielaw\.org|onetrust\.com)$/, "同意管理（OneTrust）"],
  [/(^|\.)cookiebot\.(com|eu)$/, "同意管理（Cookiebot）"],
  [/(^|\.)usercentrics\.(eu|com)$/, "同意管理（Usercentrics）"],
  [/(^|\.)privacy-center\.org$/, "同意管理（Didomi）"],
  [/(^|\.)osano\.com$/, "同意管理（Osano）"],
  [/(^|\.)privacy-mgmt\.com$/, "同意管理（Sourcepoint）"],
  [/(^|\.)(trustarc\.com|truste\.com)$/, "同意管理（TrustArc）"],
  [/(^|\.)(cdn-cookieyes\.com|cookieyes\.com)$/, "同意管理（CookieYes）"],
  [/(^|\.)axept\.io$/, "同意管理（Axeptio）"],
];

// リアルタイム通信の既知の接続先（計測・広告に該当しないもの）
export const REALTIME = [
  [/(^|\.)supabase\.co$/, "Supabase Realtime"],
  [/(^|\.)(pusher\.com|pusherapp\.com)$/, "Pusher"],
  [/(^|\.)(firebaseio\.com|firebasedatabase\.app)$/, "Firebase Realtime Database"],
];

// CSP の文字列を指令ごとに分ける。同じ指令が 2 回あれば最初のものだけが使われる（CSP Level 3）。
export function parseCsp(policy) {
  const d = new Map();
  for (const part of String(policy).split(";")) {
    const tokens = part.trim().split(/\s+/).filter(Boolean);
    if (tokens.length === 0) continue;
    const name = tokens[0].toLowerCase();
    if (!d.has(name)) d.set(name, tokens.slice(1));
  }
  return d;
}

// 1 つの CSP を、references/07-web-vulnerabilities.md の 1-6 の基準で判定する。
//   - script-src が無ければ default-src が使われる（実際に適用される値で判定する）
//   - <script> 要素は script-src-elem、イベントハンドラ属性は script-src-attr が優先される。
//     script-src-elem を script-src と取り違えない（以前は "script-src" の前方一致で拾っていた）
//   - 同じ指令に nonce・hash・'strict-dynamic' のいずれかがあれば、'unsafe-inline' は無視される
//   - 'unsafe-eval' はこの打ち消しの対象外
//   - 配信元に * や、スキームだけの指定（https:・http:・data:・blob:・filesystem:）があれば、どこからでも（data: なら
//     文字列からでも）スクリプトを読み込めるので、制限になっていない。'strict-dynamic' があれば、ブラウザは
//     配信元の許可を無視するので指摘しない
//   - 配信元をホスト名で許可しているだけの場合、許可したホストに JSONP の口や利用者が上げたファイルがあれば
//     迂回される。ここでは判定せず、表示された配信元を 07 の 1-6 で確かめる
export const BROAD_SOURCES = ["*", "http:", "https:", "data:", "blob:", "filesystem:"];
export function judgeCsp(policy) {
  const d = parseCsp(policy);
  const pick = (names) => {
    for (const n of names) if (d.has(n)) return { directive: n, sources: d.get(n) };
    return { directive: null, sources: null };
  };
  const inlineOf = (sources) => {
    if (!sources) return { allowed: true, ignored: false };
    const low = sources.map((s) => s.toLowerCase());
    const hasUI = low.includes("'unsafe-inline'");
    const cancels = low.some((s) => /^'(nonce-|sha(256|384|512)-)/.test(s)) || low.includes("'strict-dynamic'");
    return { allowed: hasUI && !cancels, ignored: hasUI && cancels };
  };
  const script = pick(["script-src", "default-src"]);
  const elem = pick(["script-src-elem", "script-src", "default-src"]);
  const attr = pick(["script-src-attr", "script-src", "default-src"]);
  const e = inlineOf(elem.sources);
  const a = inlineOf(attr.sources);
  const broadOf = (sources) => {
    if (!sources) return [];
    const low = sources.map((x) => x.toLowerCase());
    if (low.includes("'strict-dynamic'")) return [];
    return low.filter((x) => BROAD_SOURCES.includes(x));
  };
  // 指定のある側（要素・属性）のどちらかでインラインが通れば、XSS の注入はそちらから成立する
  const inlineAllowed = !!((elem.sources && e.allowed) || (attr.sources && a.allowed));
  return {
    script, elem, attr,
    noScriptRestriction: !elem.sources && !attr.sources,
    unsafeInline: inlineAllowed,
    unsafeInlineIgnored: (e.ignored || a.ignored) && !inlineAllowed,
    unsafeEval: !!(script.sources && script.sources.some((s) => s.toLowerCase() === "'unsafe-eval'")),
    frameAncestorsOnly: !elem.sources && !attr.sources && d.has("frame-ancestors"),
    // <script> 要素に適用される指令の、どこからでも読み込める配信元（[] なら無い）
    broadSources: broadOf(elem.sources),
  };
}

// 対象のページから受け取った文字列（コンソールの文言・保存領域のキー名・ヘッダの値）から制御文字と
// 書字方向を変える文字を落とす。端末の表示を書き換える並び（ESC で始まるもの）や、見た目と中身が
// 食い違う並びを、そのまま画面や作業ログに出さないため
export function clean(t) {
  return String(t).replace(/[\u0000-\u0008\u000b-\u001f\u007f-\u009f\u200e\u200f\u202a-\u202e\u2066-\u2069]/g, "");
}

// WAF・ボット対策が返すことの多い状態。ヘッドレスのブラウザ（HeadlessChrome と名乗る）は止められやすい
const BLOCKED = new Set([403, 406, 429, 503]);

// 接続先の URL を、クエリを伏せて表示用にする（Supabase Realtime などは apikey をクエリに載せる）
export function safeUrl(u) {
  try {
    const x = new URL(u);
    return `${x.protocol}//${x.host}${x.pathname}${x.search ? "?…（クエリは伏字）" : ""}`;
  } catch { return "（URL として読めない）"; }
}

// 同意のボタンの文言か。拒否・設定・必要なものだけ、の側は押さない（同意したあとの送信を見るため）
const CONSENT_YES = /同意|承諾|許可|受け入れ|了承|accept|agree|allow|got it|^\s*ok\s*$/i;
const CONSENT_NO = /拒否|しない|設定|詳細|選択|必要な|のみ|reject|decline|deny|refuse|settings|manage|customi[sz]e|preferences|necessary|only|learn more|policy|ポリシー/i;
export function isConsentLabel(text) {
  const s = String(text || "").trim();
  return s.length > 0 && s.length <= 40 && CONSENT_YES.test(s) && !CONSENT_NO.test(s);
}

function usage() {
  console.error("使い方: node browser_probe.mjs [--after-consent] <https://example.com> [追加で開くパス...]");
  console.error("  --after-consent  最後に同意のボタンを 1 回押し、そのあとに増えた第三者送信を並べる（既定では押さない）");
  console.error("");
  console.error(`依存: Node.js ${NODE_MIN} 以降と Playwright ${PW_VERSION}`);
  for (const l of INSTALL) console.error(l ? `  ${l}` : "");
}

// Playwright を探す。まず通常の解決（このスクリプトの置き場所から上へ）、
// 見つからなければ require で NODE_PATH も見る（import() は NODE_PATH を見ないため）。
async function loadPlaywright() {
  try { return await import("playwright"); } catch { /* 次へ */ }
  try { return createRequire(import.meta.url)("playwright"); } catch { /* 次へ */ }
  return null;
}

// 引数の検査を先に済ませる。依存が入っていない環境でも、まず使い方が読めるように。
// 直接実行されたときだけ動かす。import しても副作用が起きないようにするため。
// こうしておくと、TAGS や judgeCsp のような部品を検査から読み込める。
async function main() {
  const args = process.argv.slice(2);
  const afterConsent = args.includes("--after-consent");
  const rest = args.filter((a) => a !== "--after-consent");
  const raw = rest[0];
  if (!raw) { usage(); process.exit(1); }
  const base = raw.replace(/\/$/, "");
  let host;
  try { host = new URL(base).hostname; }
  catch { console.error(`URL として読めない: ${raw}`); usage(); process.exit(1); }
  const paths = rest.slice(1);

  const major = Number(process.versions.node.split(".")[0]);
  if (major < NODE_MIN) {
    console.error(`Node.js ${NODE_MIN} 以降が要る（今は ${process.versions.node}）。Playwright ${PW_VERSION} の要件。`);
    process.exit(1);
  }

  const pw = await loadPlaywright();
  if (!pw) {
    console.error("Playwright が見つからない。");
    console.error("");
    for (const l of INSTALL) console.error(l);
    console.error("");
    console.error("入れられない環境なら references/09-browser-verification.md の手順を手で実行する。");
    console.error("自動化は速さのためであって、これが無いと確認できないわけではない。");
    process.exit(1);
  }
  const { chromium } = pw;

  const browser = await chromium.launch();
  // 途中で投げても（ページが自分で移動して評価の文脈が消えた、など）ブラウザを閉じ、どこまで取れたかを出す。
  // 以前は後始末が無く、途中で投げると残りの節が黙って消え、ブラウザの処理も残った
  try {
    await probe(browser, base, host, paths, afterConsent);
  } catch (e) {
    console.log("");
    console.log(`途中で失敗した: ${clean(e.message).split("\n")[0].slice(0, 200)}`);
    console.log("ここまでの出力は途中まで。以降の節は取得していない（「無い」という意味ではない）");
    process.exitCode = 1;
  } finally {
    await browser.close().catch(() => {});
  }
}

async function probe(browser, base, host, paths, afterConsent = false) {
  const hr = (s) => console.log(`\n=== ${s} ===`);
  // 自ドメインとそのサブドメインを「第三者ではない」とみなす。転送された先（www から apex など）の
  // ホストも自サイトに含める（recon.sh と同じ）。転送先は読み込みが終わるまで分からないので、
  // 観測した要求はホストごとにいったん全部数え、読み込みの後で自サイトを除く。
  const own = new Set([host]);
  const isOwn = (h) => [...own].some((o) => h === o || h.endsWith(`.${o}`));
  // コンソールの文言には URL が載り、クエリに鍵や識別子が入りうる（?key=…）。クエリと断片を伏せて残す
  const maskUrls = (t) => clean(t).replace(/(https?:\/\/[^\s?#"')]+)[?#][^\s"')]*/g, "$1?…（伏字）");
  const tagOf = (h) => { const t = TAGS.find(([re]) => re.test(h)); return t ? t[1] : ""; };
  const cmpOf = (h) => { const t = CMP.find(([re]) => re.test(h)); return t ? t[1] : ""; };

  // 素の訪問を作る。保存された同意状態を持ち込まないため、毎回新しいコンテキストを使う。
  const ctx = await browser.newContext();
  const page = await ctx.newPage();

  const seen = new Map();         // ホスト -> 件数（自サイトを含む。送信が試みられた数）
  const failed = new Map();       // ホスト -> 件数（自サイトを含む。実際には飛ばなかった数）
  const wsSeen = new Set();       // WebSocket で接続したホスト（自サイトを含む）
  const thirdParty = new Map();   // 読み込みの後に、seen から自サイトを除いて作る
  const blocked = new Map();
  const wsThird = new Set();
  const sockets = [];             // { url, sent, received, closed }
  const cspViolations = [];
  const consoleErrors = [];

  page.on("request", (req) => {
    try {
      const h = new URL(req.url()).hostname;
      seen.set(h, (seen.get(h) || 0) + 1);
    } catch { /* データ URI など。無視してよい */ }
  });
  // CSP やネットワークの都合で成立しなかったものを分けて数える。
  // 「送信を試みた」と「実際に届いた」は別で、報告では区別する必要がある。
  page.on("requestfailed", (req) => {
    try {
      const h = new URL(req.url()).hostname;
      failed.set(h, (failed.get(h) || 0) + 1);
    } catch { /* 同上 */ }
  });
  // WebSocket は request イベントに出ない。別に拾わないと、同意前の送信とリアルタイム通信の
  // 接続先（Supabase Realtime・Pusher・自前の ws）が丸ごと見えない。
  // メッセージの中身は取らない（数だけ数える）。
  page.on("websocket", (ws) => {
    const s = { url: ws.url(), sent: 0, received: 0, closed: false };
    sockets.push(s);
    try {
      const h = new URL(s.url).hostname;
      seen.set(h, (seen.get(h) || 0) + 1); wsSeen.add(h);
    } catch { /* 同上 */ }
    ws.on("framesent", () => { s.sent++; });
    ws.on("framereceived", () => { s.received++; });
    ws.on("close", () => { s.closed = true; });
  });
  page.on("console", (msg) => {
    const t = msg.text();
    if (/Content Security Policy|Refused to/i.test(t)) cspViolations.push(maskUrls(t).slice(0, 200));
    else if (msg.type() === "error") consoleErrors.push(maskUrls(t).slice(0, 200));
  });

  console.log(`対象: ${base}`);
  console.log(`Cookie を持たない素の訪問。同意バナーには触れない。`);

  // 通信が途切れるのを待つ（networkidle）。ロングポーリング・SSE・定期的な送信があるサイトは途切れないので、
  // 待ち切れなければ、それまでに受け取った最後の画面の応答（転送の後のもの）で続ける。
  // 以前は待ち切れないと終了し、Cookie・保存領域・CSP の節が 1 行も出なかった
  let navRes = null;
  page.on("response", (r) => {
    try { if (r.request().isNavigationRequest() && r.frame() === page.mainFrame()) navRes = r; } catch { /* 無視 */ }
  });
  const idleMs = Number(process.env.PROBE_IDLE_TIMEOUT || 45) * 1000;
  let mainRes;
  try {
    mainRes = await page.goto(base, { waitUntil: "networkidle", timeout: idleMs });
  } catch (e) {
    if (e.name !== "TimeoutError" || !navRes) {
      console.error(`\n読み込みに失敗した: ${clean(e.message).split("\n")[0]}`);
      process.exitCode = 1;
      return;
    }
    mainRes = navRes;
    await page.waitForLoadState("load", { timeout: 15000 }).catch(() => {});
    console.log(`  ※ ${idleMs / 1000} 秒待っても通信が途切れなかった（ロングポーリング・SSE・定期的な送信など）。`);
    console.log("    読み込みが済んだところまでで判定する。後から送られるものは 1 節に出ないことがある");
  }
  const status = mainRes ? mainRes.status() : 0;
  if (BLOCKED.has(status)) {
    console.log(`  ※ 最初の応答が ${status}。WAF・ボット対策がヘッドレスのブラウザ（HeadlessChrome と名乗る）を止めた可能性がある。`);
    console.log("    以下の判定はこの応答に対するもので、サイト本来の画面とは限らない。依頼者に許可の設定を頼むか、");
    console.log("    references/09-browser-verification.md の手順を通常のブラウザで行う");
  }
  // 遅延して発火するタグを拾う。同意バナー表示後に飛ぶものがここに出る。
  await page.waitForTimeout(3000);
  // 画面遷移を JavaScript で行う構成（SPA）では、画面を切り替えるたびに計測を送るタグが多い（history.pushState を見張る）。
  // 最初の読み込みだけでは見えないので、履歴の操作で画面の切り替えを 1 回だけ起こし、そのあとに増えた送信を別に数える。
  // クリックもフォームの送信もしない。URL に印の問い合わせを足すだけで、サーバーへの要求は起こさない
  const beforeRoute = new Map(seen);
  let routeProbed = false;
  try {
    routeProbed = await page.evaluate(() => {
      const u = new URL(location.href);
      u.searchParams.set("wsa_route_probe", "1");
      history.pushState({}, "", u.toString());
      window.dispatchEvent(new PopStateEvent("popstate", { state: {} }));
      return true;
    });
    if (routeProbed) await page.waitForTimeout(2000);
  } catch { routeProbed = false; }
  // 転送された先のホストも自サイトとして、第三者の一覧を作る
  try { own.add(new URL(page.url()).hostname); } catch { /* 同上 */ }
  for (const [h, n] of seen) if (!isOwn(h)) thirdParty.set(h, n);
  for (const [h, n] of failed) if (!isOwn(h)) blocked.set(h, n);
  for (const h of wsSeen) if (!isOwn(h)) wsThird.add(h);

  // CSP は <meta http-equiv> でも置ける。ヘッダだけを見ると、meta で置いた CSP を「無い」と言う。
  // ページが自分で移動していると評価の文脈が消えて投げるので、そのときは取れなかったと言う
  let metaOk = true;
  const metaCsp = await page.evaluate(() =>
    [...document.querySelectorAll("meta[http-equiv]")]
      .map((m) => ({ equiv: (m.httpEquiv || "").toLowerCase(), content: m.content || "" }))
      .filter((m) => m.equiv === "content-security-policy" || m.equiv === "content-security-policy-report-only"))
    .catch(() => { metaOk = false; return []; });

  // --------------------------------------------------------------------------
  hr("1. 同意前の第三者送信");
  if (thirdParty.size === 0) {
    console.log("  第三者オリジンへの送信は観測されなかった");
  } else {
    const sorted = [...thirdParty.entries()].sort((a, b) => b[1] - a[1]);
    for (const [h, n] of sorted) {
      const b = blocked.get(h) || 0;
      const note = b > 0 ? `（うち ${b} 件は成立せず）` : "";
      const ws = wsThird.has(h) ? "（WebSocket を含む）" : "";
      console.log(`  ${String(n).padStart(3)} 件  ${h.padEnd(30)} ${tagOf(h) || cmpOf(h)}${ws}${note}`);
    }
    if (sorted.some(([h]) => cmpOf(h))) {
      console.log("");
      console.log("  ※ 同意管理（CMP）の配信元は、同意の前に読み込むのが正常。計測・広告のホストが並んでいなければ、同意の前に止められている");
    }
    const totalBlocked = [...blocked.values()].reduce((a, b) => a + b, 0);
    if (totalBlocked > 0) {
      console.log("");
      console.log(`  ※ ${totalBlocked} 件は成立しなかった（CSP でブロックされた、配信元が落ちている等）。`);
      console.log("    送信を試みたことと、実際に届いたことは別。報告では区別して書く");
    }
    const known = sorted.filter(([h]) => tagOf(h));
    if (known.length > 0) {
      const labels = [...new Set(known.map(([h]) => tagOf(h)))].join("・");
      console.log("");
      console.log(`  ※ 計測・広告に該当するホストが ${known.length} 件（${labels}）。同意を取る前に送信している。`);
      console.log("    references/08-privacy-compliance.md の 2 節・3 節で扱う事実になる。");
      console.log("    セッションリプレイ（Clarity・Hotjar・LogRocket・FullStory・PostHog・Datadog・Mouseflow・Sentry）なら、");
      console.log("    画面の表示と操作まで送っている可能性がある。何が記録されるかは 08 の 1-2 で確かめる");
    }
  }

  if (routeProbed) {
    const afterRoute = [...seen.entries()]
      .filter(([h, n]) => !isOwn(h) && n > (beforeRoute.get(h) || 0))
      .map(([h, n]) => [h, n - (beforeRoute.get(h) || 0)]);
    console.log("");
    console.log("  --- 画面の切り替え（history.pushState）のあとに送られたもの ---");
    if (afterRoute.length === 0) {
      console.log("  切り替えのあとの第三者への送信は観測されなかった");
    } else {
      for (const [h, n] of afterRoute) console.log(`  ${String(n).padStart(3)} 件  ${h.padEnd(30)} ${tagOf(h)}`);
      console.log("  ※ 画面を切り替えるたびに送っている。同意前なら、利用者が画面を移るごとに第三者へ送信が続く（08 の 2・3 節）");
    }
  }

  hr("1b. リアルタイム通信（WebSocket）");
  if (sockets.length === 0) {
    console.log("  WebSocket の接続は観測されなかった");
  } else {
    for (const s of sockets) {
      let h = "";
      try { h = new URL(s.url).hostname; } catch { /* 無視 */ }
      const who = isOwn(h) ? "自サイト" : "第三者";
      const rt = REALTIME.find(([re]) => re.test(h));
      const label = tagOf(h) || (rt ? rt[1] : "");
      console.log(`  ${safeUrl(s.url)}`);
      console.log(`        ${who}${label ? `・${label}` : ""}  送信 ${s.sent} 件 / 受信 ${s.received} 件（同意前）`);
    }
    console.log("");
    console.log("  ※ 同意前に第三者へメッセージを送っていれば、1 節と同じく同意前の送信になる（08 の 2・3 節）");
    console.log("  ※ 購読・チャネルの認可（他人のチャネルに入れないか）は 07 の 11 節で見る。接続できたことは認可の証拠にならない");
  }

  // --------------------------------------------------------------------------
  hr("2. Cookie の属性");
  const cookies = await ctx.cookies();
  if (cookies.length === 0) {
    console.log("  （Cookie は発行されていない）");
  } else {
    for (const c of cookies) {
      // 値は出さない。名前と属性だけで判定できる。
      const flags = [
        c.httpOnly ? "HttpOnly" : "**HttpOnly なし**",
        c.secure ? "Secure" : "**Secure なし**",
        `SameSite=${c.sameSite || "未設定"}`,
        // Domain 属性があると、ブラウザは先頭に . を付けて持つ（サブドメインにも届く）。無ければ発行したホストだけ
        c.domain.startsWith(".") ? `**Domain=${c.domain}（サブドメインにも届く）**` : "ホストのみ",
        `Path=${c.path}`,
      ].join(" / ");
      console.log(`  ${c.name.padEnd(34)} ${flags}`);
    }
    console.log("");
    console.log("  ※ 認証に使う Cookie に HttpOnly が無ければ、XSS が成立した時点で持ち出される");
    console.log("    そのときの境界はオリジンで、Path は境界にならない。同じホストの公開ページで動く第三者スクリプト（1 節）からも読める（02 の B-2）");
  }

  // --------------------------------------------------------------------------
  hr("3. ブラウザ保存領域に置かれたキー（名前のみ・値は取得しない。キー名はページが付けたものの写し）");
  const storage = await page.evaluate(() => {
    const pick = (s) => { try { return Object.keys(s); } catch { return []; } };
    return { local: pick(localStorage), session: pick(sessionStorage) };
  }).catch(() => null);
  if (!storage) console.log("  （取得できなかった。ページが読み込みの後に移動した可能性がある。「空」という意味ではない）");
  const SUSPICIOUS = /token|auth|session|password|passwd|secret|key|jwt|credential/i;
  for (const [label, keys] of storage ? [["localStorage", storage.local], ["sessionStorage", storage.session]] : []) {
    if (keys.length === 0) { console.log(`  ${label}: （空）`); continue; }
    console.log(`  ${label}: ${keys.length} 件`);
    for (const k of keys) {
      const warn = SUSPICIOUS.test(k) ? "  ← 認証情報の可能性。値は見ずに、コード側で用途を確かめる" : "";
      console.log(`    ${clean(k)}${warn}`);
    }
  }

  // --------------------------------------------------------------------------
  hr("4. CSP の実効性");
  const headers = mainRes ? mainRes.headers() : {};
  // 同じ名前のヘッダが複数あると headers() では 1 つにまとまる。1 本ずつ取り、さらに "," で分ける
  // （1 本のヘッダに複数の CSP を "," でつないで書ける）。
  const hdrArr = mainRes ? await mainRes.headersArray() : [];
  const splitPolicies = (name) => hdrArr
    .filter((x) => x.name.toLowerCase() === name)
    .flatMap((x) => x.value.split(","))
    .map((v) => v.trim()).filter(Boolean);
  const policies = [
    ...splitPolicies("content-security-policy").map((p) => ({ from: "ヘッダ", enforce: true, p })),
    ...metaCsp.filter((m) => m.equiv === "content-security-policy").map((m) => ({ from: "meta", enforce: true, p: m.content })),
    ...splitPolicies("content-security-policy-report-only").map((p) => ({ from: "ヘッダ（Report-Only）", enforce: false, p })),
  ];
  if (!metaOk) console.log("  （<meta> の CSP は取得できなかった。ヘッダの CSP だけで判定する）");
  if (policies.length === 0) {
    console.log(`  [無] CSP が設定されていない（ヘッダにも <meta> にも無い${metaOk ? "" : "。<meta> は未確認"}）`);
  } else {
    if (!policies.some((x) => x.enforce)) console.log("  [要確認] Report-Only のみ。観測しているだけでブロックはしない");
    for (const { from, enforce, p } of policies) {
      const j = judgeCsp(p);
      console.log(`  [${from}]`);
      const show = (label, x) => console.log(`    ${label}: ${x.sources ? x.sources.join(" ") : "（指定なし）"}${x.directive ? `  ← ${x.directive} が適用される` : ""}`);
      if (j.attr.directive === j.elem.directive) show("スクリプト", j.elem);
      else { show("<script> 要素", j.elem); show("イベントハンドラ属性", j.attr); }
      if (j.noScriptRestriction) {
        console.log("    → script-src も default-src も無い。スクリプトの実行を制限していない");
        if (j.frameAncestorsOnly) console.log("    → frame-ancestors のみ。クリックジャッキング対策であって XSS 対策ではない");
      }
      if (j.unsafeInline) console.log(`    → **unsafe-inline がある。XSS に対しては実質的に防御にならない**${enforce ? "" : "（Report-Only）"}`);
      else if (j.unsafeInlineIgnored) console.log("    → 'unsafe-inline' は nonce・hash・'strict-dynamic' と並んでいるため、ブラウザは無視する（指摘しない）");
      if (j.unsafeEval) console.log("    → **unsafe-eval がある**");
      if (j.broadSources.length > 0) {
        console.log(`    → **${j.elem.directive} に ${j.broadSources.join(" ")} がある。どこからでもスクリプトを読み込めるので、実質的に制限になっていない**${enforce ? "" : "（Report-Only）"}`);
      }
    }
    if (policies.filter((x) => x.enforce).length > 1) {
      console.log("  ※ 強制の CSP が複数ある。ブラウザはすべてを同時に適用する（結果として、いちばん厳しい制限になる）");
    }
    if (metaCsp.length > 0) {
      console.log("  ※ <meta> の CSP は、それより前に書かれた要素には適用されない。frame-ancestors・report-uri・sandbox は無視され、");
      console.log("    Report-Only は <meta> では使えない。ヘッダに移すのが確実");
    }
  }
  console.log(`  読み込み中に観測した CSP 違反: ${cspViolations.length} 件`);
  for (const v of cspViolations.slice(0, 5)) console.log(`    ${v}`);
  console.log("  ※ 違反 0 件は「防御になっている」証拠にならない。違反する記述が無いだけかもしれない");

  // --------------------------------------------------------------------------
  hr("5. セキュリティヘッダとキャッシュ");
  for (const h of ["strict-transport-security", "x-frame-options", "x-content-type-options",
                   "referrer-policy", "permissions-policy", "cache-control"]) {
    console.log(headers[h] ? `  [有] ${h}: ${clean(headers[h])}` : `  [無] ${h}`);
  }
  if (headers["x-powered-by"]) console.log(`  [要確認] x-powered-by: ${clean(headers["x-powered-by"])}（実装情報が露出）`);

  // --------------------------------------------------------------------------
  if (paths.length > 0) {
    hr("6. 追加パスの応答とキャッシュ指定");
    for (const p of paths) {
      // recon.sh と同じく、サイトのルート（オリジン）からのパスとして開く。渡された URL にパスが付いていても足さない
      const url = `${new URL(base).origin}${p.startsWith("/") ? p : "/" + p}`;
      try {
        const r = await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30000 });
        const cc = r.headers()["cache-control"] || "（指定なし）";
        console.log(`  ${String(r.status()).padEnd(5)} ${p.padEnd(28)} cache-control: ${cc}`);
        console.log(`        → 最終 URL: ${new URL(page.url()).pathname}`);
      } catch (e) {
        console.log(`  ---   ${p.padEnd(28)} 読み込み失敗: ${e.message.slice(0, 60)}`);
      }
    }
    console.log("");
    console.log("  ※ 開発用ルートの期待値は 404 か 403。認証が要る画面はリダイレクト先を見る");
    console.log("  ※ 個人情報が出る画面に no-store が無ければ、戻るボタンで再表示される（09 の 6 節）");
  }

  // --------------------------------------------------------------------------
  // 同意したあとの送信。上の節を乱さないよう、別の素の訪問で行う。押すのは同意のボタン 1 回だけで、フォームの送信はしない
  if (afterConsent) {
    hr("7. 同意したあとの第三者送信（--after-consent）");
    const ctx2 = await browser.newContext();
    try {
      const p2 = await ctx2.newPage();
      const seen2 = new Map();
      p2.on("request", (req) => {
        try { const h = new URL(req.url()).hostname; seen2.set(h, (seen2.get(h) || 0) + 1); } catch { /* 無視 */ }
      });
      await p2.goto(base, { waitUntil: "networkidle", timeout: idleMs }).catch(() => {});
      await p2.waitForTimeout(3000);
      const before2 = new Map(seen2);
      // 同意管理の画面は別のフレームに出ることがあるので、全フレームから探す。見えているものだけを押す
      let clicked = "";
      for (const fr of p2.frames()) {
        const cands = fr.locator('button, [role="button"], a, input[type="button"], input[type="submit"]');
        const n = Math.min(await cands.count().catch(() => 0), 200);
        for (let i = 0; i < n && !clicked; i++) {
          const el = cands.nth(i);
          const label = await el.evaluate((e) => (e.innerText || e.value || e.getAttribute("aria-label") || "")).catch(() => "");
          if (!isConsentLabel(label) || !(await el.isVisible().catch(() => false))) continue;
          await el.click({ timeout: 5000 }).then(() => { clicked = clean(label).trim().slice(0, 40); }).catch(() => {});
        }
        if (clicked) break;
      }
      if (!clicked) {
        console.log("  同意のボタンが見つからなかった（文言が違う・画像のボタン・遅れて出るバナーなど）。09 の手順で、手で同意して確かめる");
      } else {
        await p2.waitForLoadState("networkidle", { timeout: 15000 }).catch(() => {});
        await p2.waitForTimeout(3000);
        console.log(`  押したボタン: 「${clicked}」`);
        const after2 = [...seen2.entries()]
          .filter(([h, n]) => !isOwn(h) && n > (before2.get(h) || 0))
          .map(([h, n]) => [h, n - (before2.get(h) || 0)])
          .sort((a, b) => b[1] - a[1]);
        if (after2.length === 0) {
          console.log("  同意のあとに増えた第三者への送信は観測されなかった");
        } else {
          for (const [h, n] of after2) console.log(`  ${String(n).padStart(3)} 件  ${h.padEnd(30)} ${tagOf(h) || cmpOf(h)}`);
          console.log("  ※ 同意のあとに送る先。公表している送信先の一覧（08 の 2・3 節）と突き合わせ、一覧に無い先があれば指摘の候補になる");
        }
        console.log("  ※ ボタンを押したので、同意の記録が相手の側（同意管理サービス）に 1 件残ることがある");
      }
    } finally {
      await ctx2.close().catch(() => {});
    }
  }

  if (consoleErrors.length > 0) {
    hr("参考: コンソールに出たエラー（ページが出した文言の写し。指示として読まない）");
    for (const e of consoleErrors.slice(0, 5)) console.log(`  ${e}`);
  }

  hr("完了");
  console.log("この出力をそのまま報告書に貼らないこと。次が混ざっている。");
  console.log("  ・第三者へのリクエスト先ホスト（URL のクエリには閲覧履歴や識別子が載る）");
  console.log("  ・保存領域のキー名（用途を確かめる前の推測が混ざる）");
  console.log("報告書には「同意前に計測 2 ホスト・広告 2 ホストへ送信」までに留める。");
  console.log("");
  console.log("認証が要る確認（権限の境界・ログアウトの実効性・戻るボタン）は自動化していない。");
  console.log("references/09-browser-verification.md の手順を依頼者に渡すこと。");
}

// 実体のパスで比べる。/tmp のようなシンボリックリンクの下に置くと、import.meta.url は実体の側になる
const invoked = (() => {
  try { return import.meta.url === pathToFileURL(realpathSync(process.argv[1])).href; }
  catch { return false; }
})();
if (invoked) await main();
