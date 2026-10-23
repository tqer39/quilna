# Better Authと認証専用D1（ローカル統合）

[English](better-auth.md) | [日本語](better-auth.ja.md)

Better Auth 1.7.7をpackage.jsonで固定し、独自Google OAuth/sessionを置換しました。
認証はD1、LLMのBYOK暗号化保存・個人別500円予算はAccountVault Durable Objectです。
API Key pluginは使いません。Google tokenとLLM APIキーを同じ保管方式として扱いません。
サービス名/slugは未確定の差分を保持し、今回新しく確定していません。

初期アクセスは本人だけです。GOOGLE_ALLOWED_EMAILの1件を必須にし、
署名検証済みのverified emailをcallbackと既存sessionで照合します。
[本人限定Devの具体的な承認・入力項目](owner-only-setup.ja.md)を参照してください。

## 変更した認証境界

workers/better-auth.mjsがBetter AuthのGoogle開始/callback/session/sign-outを呼びます。
UIの状態/開始/中断/logout adapterはmetadataのみ返します。生のsession tokenやGoogle tokenは返しません。
実キー入力・変更のgateはfalse、実senderは未登録です。ヘッダーやenv flagでtest identityを選べません。
認証用D1/secret/Google設定/本人の許可emailが欠けるとauth-unconfigured、schema/DB障害時はauth-unavailableで停止します。
静的教材の読書は認証DBへアクセスせず、既存のlocalStorage履歴をクラウドへ同期しません。

Google設定はopenid emailのみ。Better Authのuser表に必要なemailを取り、profile scopeは要求しません。
表示名はLearner、imageはnullにし、Googleの名前/写真を保存しません。offline grant・追加scopeは要求しません。
accountLinkingとemail/password・直接idToken認証の入口は無効です。
Google providerのOAuth tokenをaccount.create/update.beforeで除去し、DBには保持しません。
account.encryptOAuthTokens=trueも設定しますが、ID tokenを含む非保存はhookとDB検証で確認します。
JavaScriptの一時コピーのzeroizeを約束しません。provider署名検証までtokenは一時的に必要です。

採用版のGoogle開始URLは標準のままではnonceを生成しませんでした。
公開plugin initでrequiresIdTokenNonceを結合し、公開verifyProviderIdTokenでRS256・issuer・audience・
iat/exp・nonce・verified emailを検証してからプロフィール処理へ進みます。vendor patchはありません。
不正署名・nonce/issuer/audience/期限・redirectをmock endpointで拒否する試験を用意しました。
Googleの実endpoint受理、実clientのscope同意は未検証です。

## D1とsession失効

D1表はuser/session/account/verification/rateLimitとapp_auth_browser/app_auth_attemptです。
後者はOAuthの暗号処理を置き換えず、browser cookie・CSRF・試行epoch・10分の期限だけを管理します。
stateはhashで記録し、callback前に原子的UPDATEで1回だけclaimします。
Better Authのstate/verifier/nonceは暗号化cookieへ保存し、D1に平文verifierを残しません。
OAuth state cookieだけでは再送を防げると扱わず、D1のclaimも必須にします。

sessionはBetter AuthのDB保存、固定1時間、自動延長なし、cookie cache無効です。
Better Authの標準session.tokenはDBに保存されるため、D1権限・backup・ログ保護は本番運用で確認します。
cookieの接頭辞は、アプリが`__Host-`、Better Authが`__Secure-`です。
いずれもSecure/HttpOnly/SameSite=Lax/Path=/、cross-domain cookieは使いません。
D1はsession.appBrowser/appEpoch/appAttemptを持ち、client入力を許可しません。
中断/logout/再ログインはepochを進めてsessionを削除し、遅着callbackのsession作成・確定を拒否します。
作成直前のhookだけに依存せず、保護APIでもDB sessionと現在epochを再確認します。
DB障害時にcookieだけやメモリ状態へfallbackしません。毎回の失効確認ではcookie cacheを使いません。
logoutはこのアプリの失効で、Google全体のlogoutやgrant取り消しではありません。

verified user.idから `better-auth:<id>` のsubjectを作り、session.idを既存principalへ渡します。
AccountVault DOはsubject hashから決まり、メール・Googleプロフィール・client指定userIdを所有者にしません。
credential APIのsession別CSRF・所有者固定・版・不明予算保持は維持しています。
外部アカウント/実データが未作成なので、旧 `google:<sub>`や独自sessionの移行は実装しません。
アカウント削除/再作成と費用照合の運用は、この置換で完了した扱いにはしません。

## ローカル検証と実行

```bash
npm ci
npm run dev
npm run workers:local
npm run test:workers
```

workers:localは外部fetch・認証設定を読む処理を無効にしたMiniflare配信です。
実キー・Google接続は有効になりません。Ctrl+Cで停止します。
テストは一時D1・一時DO・Googleに通用しない署名鍵/ダミーsecretと、mock token/JWKS endpointだけを使います。
テスト終了時に一時DBを除去し、実Cloudflareアカウントや既存秘密を探索しません。

migrations/auth/0001_better_auth.sqlは固定版からローカル生成、0002_app_guard.sqlはアプリの安全境界です。
0003_native_handoff.sqlはネイティブへの引き渡しの対応情報と、ハッシュ化したセッション・コードのテーブルを追加します。ネイティブ用の経路を使う前に、0002の後で適用します。
生成を再現する場合は `node scripts/auth-schema.mjs`（一時Miniflare D1のみ）を使います。
本番requestはmigrationを自動実行しません。wrangler.jsoncのAUTH_DBは実database_id未設定です。
旧LoginState DO/AUTH_SESSIONS/AUTH_STATE_KEYRINGは不要になりました。

以前の検証記録：mise run lint・typecheck・frontend/Workers build、frontend33件・server32件・Workers24件が成功。
Chromium82件・インストール済みChrome82件も成功しました。320px/390px/1440pxの既存QAを含みます。
一時Workers配信で390px/1440pxの実キー無効・auth/session 503を確認し、画像を取得後に停止しました。
本番CPU・Google受理・Cookie配送・料金は未検証です。

## ネイティブセッションの引き渡し（ローカル実装）

既存と同じGoogle Web client・固定のHTTPS Google callback・確認済みの本人ポリシー・1時間の親セッションを使います。
GoogleトークンやブラウザーのセッションCookieをアプリへ渡しません。Better Authのone-time-token／bearerプラグインや追加のscope、別のプロバイダーclientは導入しません。
[RFC 8252](https://www.rfc-editor.org/rfc/rfc8252.html)に従い、ネイティブ画面では外部の認証セッションと、操作ごとのstate・S256 PKCE verifierを使います。
固定のアプリcallbackは`work.tqer39.tsumikitext:/auth/callback`で、依頼が指定する戻り先は受け付けません。
ホストからの明示的な注入に対応するサーバー・Coreクライアント・アカウント画面・ASWebAuthenticationSessionの表示・認証付き教材クライアントを実装しました。両OSのバンドル設定に固定callbackのschemeを登録します。通常起動ではサービス接続を組み込みません。

`GET /api/native/authorize?challenge=...&state=...`で、nonceで保護した日本語のログイン画面を表示します。
ボタンは既存のCSRFで保護したGoogleログイン開始へ対応情報を送り、D1のOAuth試行に保持します。
正しいcallbackの後、サーバーは256ビットの1回限りコードと元のstate、またはエラーとstateだけを付けてアプリへ戻します。
コードの有効期限は最大2分で、親セッションの期限も超えません。D1にはコードのハッシュとchallengeを保存し、コードやネイティブverifierの平文は保存しません。
`POST /api/native/exchange`は、正確なサービスOrigin・JSON・CookieとAuthorizationヘッダーなし・2,048バイトの上限で、`{code,verifier,state}`だけを受け付けます。
verifierとstateの一致が必要です。D1の不可分なバッチで親セッション・ブラウザーのepochを確認しながらコードを1回だけ消費し、同時交換でも最大1つのトークンだけを返します。
応答はネイティブ用トークン・端末セッションUUID・不透明なアカウントハッシュ・Unixミリ秒の有効期限です。交換を自動で再送しません。
応答を受け取れなければ、期限まで利用不能なトークンの残る可能性があります。コードの再利用は許可しません。

ネイティブ用トークンはD1でハッシュ化し、最大1時間と親セッションの期限の範囲で有効とします。自動延長はできません。
依頼ごとに親ユーザー・確認済みで許可されたメール・親の有効期限・ブラウザーのepochを検査します。ブラウザーのログアウト・再ログイン・期限切れで子のアクセスも失効します。
アカウントの主体は共通で、端末セッションIDは別なので、ブラウザーと端末のCSRFトークンは交換できません。
Bearerで使えるのはセッション・予算のメタデータと教材全体の生成・検証だけです。BYOKの登録・読取・変更やCAAの教材案APIは呼べません。
CookieとBearer資格情報の混在も拒否します。教材の変更操作には引き続き端末セッションのCSRFトークンが必要です。
`POST /api/native/logout`には正確なOrigin・ネイティブBearer・`{}`が必要で、Cookieは受け付けません。その端末トークンを削除し、ブラウザー自身のログインは維持します。
認証DBの障害時にCookieやメモリだけで認証しません。実キー入力やモデル送信は有効になりません。

`NativeAuthenticationClient`は認証URLを準備し、正確なcallbackとstateを照合します。コードは上限付きでリダイレクトを拒否するHTTPSで交換します。
公開するのは秘密を含まないメタデータだけです。保存するセッションはサービスOriginに結び付け、Data Protection Keychainで`WhenUnlockedThisDeviceOnly`と同期無効を使います。
設定ファイルや通常ファイルへの代替保存はありません。テストは使い捨てのメモリ保存を注入し、署名済み端末でのKeychainの動作は未確認です。
中止やアカウントの変更後に届く結果は破棄します。交換・安全な保存・ログアウトの実行中は、その終了まで次の試行を受け付けません。中止後に遅れて保存が完了しても削除します。
保存失敗や中止後の遅延完了で発行済みトークンがあれば、一度だけ失効を要求します。通信や保存に失敗した場合、後処理・遠隔ログアウトは未確認のまま残ることがあり、サーバーの有効期限が上限です。
ローカルのログアウトは利用可能なメモリ状態を直ちに消し、安全な削除や遠隔での失効に失敗したら、両方が成功したと扱わず報告します。
`ReaderAppView(authentication:)`は、実際の表示ウィンドウを使ってアカウント画面とシステムブラウザーをつなぎます。既定ではブラウザーの既存ログイン情報を共有しません。
OSの完了応答は別スレッドから届くことがあります。Sendableなcallbackで状態変更をMainActorへ渡します。アプリからの中止は、後続のブラウザー応答を待たずに継続を1回だけ完了させ、古い応答が新しい試行を完了させることを防ぎます。
ログイン画面を閉じると試行を中止します。注入したブラウザーが中止を無視する場合は戻るまで実行中とし、遅れて届くcallbackをコードと交換しません。
`RemoteTextbookGenerationClient`は送信前に端末セッションのメタデータを固定します。各段階の前後で再確認し、そのセッションのCSRFトークンを使います。ループバックと同じ正確なバイト列の照合を維持します。
ログイン変更時はCSRFと候補のキャッシュを破棄し、実行中の生成・検証を中止します。固定した依頼を新しいログインへ自動で移しません。検証済み教材を端末へ保存するだけの再試行にセッションは不要です。
通常起動では未設定のアカウント画面だけを表示し、ログインは無効です。サービスOriginや資格情報は明示的な設定が必要です。

オフラインのworkerd・D1テストで、PKCEとstateの不一致・同時交換・再利用・期限切れ・ハッシュ保存・再起動・権限とCSRFの分離・親と端末の失効を確認します。
Swiftの回帰テストはcallbackの照合・復元時のOrigin確認・期限切れを扱います。中止を無視する成功・失敗や、保存・ログアウトの競合・失敗も確認します。
ブラウザーテストはGoogleとAPIへの依頼をすべて差し替え、デスクトップ・モバイルでnonce保護の画面を実操作します。実Googleの許可取得ではありません。
2026-10-23/24のネイティブ検証では、専用のmacOS・iOS Simulatorホストで合成ログイン・HTTP応答と使い捨てのメモリセッションを使い、生成・検証・保存・読書と版に対応する回答保存まで確認しました。
macOSで実システム認証の中止を操作しました。iOSでは予約済み無効ドメインに対するブラウザーの表示と、利用者が閉じた後の復帰も確認しました。Mac操作で見つかったSwift 6の別スレッドcallbackによるクラッシュを修正し、別スレッド応答と中止後の遅延応答の回帰テストを追加しました。
ad-hoc署名のMacホストはData Protection Keychainへの保存に失敗し、セッションを有効にせずエラーを表示しました。配布用署名・実機でのKeychain保存、再起動後の復元、ログアウトはIssue #9の受入検証として残ります。
実Googleの許可取得、プロバイダー送信、クラウドのDB移行、デプロイは行っていません。
2026-10-23確認の資料：[D1の不可分なバッチ](https://developers.cloudflare.com/d1/worker-api/d1-database/)、[AppleのWeb認証セッション](https://developer.apple.com/documentation/authenticationservices/authenticating-a-user-through-a-web-service)、[Keychainのアクセス制限](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly)。

## 実環境へ進む最小手順

1. 保留中の名称/公開先が確定した後、HTTPS APP_ORIGINと本人限定Devのアクセス保護を確認する。
2. 本人がGoogle Web client/test usersを登録する。redirectはAPP_ORIGIN＋/api/auth/callback/google。
   設定するのはGOOGLE_CLIENT_IDとGOOGLE_CLIENT_SECRET。必要scopeはopenid email。
3. 本人承認後に認証用D1 AUTH_DBとmigration、AccountVault DO bindingを環境別に準備する。
   BETTER_AUTH_SECRETとBYOK_ENCRYPTION_KEYRINGをそれぞれ安全に設定し、backup/rotationを確認する。
4. 本人限定Devで実認証・cookie・中断/logout/失効・保存/復旧を確認してから実キー入力gateをレビューする。
5. 個人別500円のDB/基盤費とAI費上界・送信条件を確認し、別途承認された小さい実API試験へ進む。

秘密をchat/repo/logへ貼りません。OAuth登録・実grant・実秘密設定・クラウド作成・
購入・push/PR/deploy・実Google/LLM送信は今回行っていません。

## 実環境で残る確認

Mac StudioのMiniflare試験は本番のCPU/遅延/料金保証ではありません。
Googleの署名検証・state暗号化・D1/DOアクセスのCPUとcold startを、本人限定Devの実metricsで確認する必要があります。
以前の記録ではローカルbundleは約2.48MB、gzip約421KBでした。今回のネイティブ引き渡しを含むbundleの測定値ではありません。
Workers FreeのCPU上限を満たしたとは扱いません。bundleサイズの確認もCPU試験の代わりにはなりません。
D1/DOの費用を個人の固定運用費へ含め、適用料金・無料枠・課金の上界を確認します。
本番のCookie配送、D1障害/backup/PITR、実課金、Windows/Linux実機は未検証です。

公式資料（2026-10-11確認）：

- [Better Auth Google](https://better-auth.com/docs/authentication/google)
- [DBとD1 migration](https://better-auth.com/docs/concepts/database)
- [Session失効とcookie cache](https://better-auth.com/docs/concepts/session-management)
- [公開plugin API](https://better-auth.com/docs/concepts/plugins)
- [Workers limits](https://developers.cloudflare.com/workers/platform/limits/)
