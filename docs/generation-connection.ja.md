# 実生成の接続判断（未接続）

[English](generation-connection.md) | [日本語](generation-connection.ja.md)

今回動くのは質問保存・本人の手動追加案・差分確認・ローカル教材版の反映です。
AI 生成は未接続です。通常UIに生成成功のfixtureや自動生成風の候補はありません。
外部送信・API 呼び出し・課金・キー取得・OAuth登録・デプロイは実行していません。
既存のCodexログインや見えるAPI設定は、教材サービスの送信・課金許可と扱いません。
秘密ファイル・キー値・トークンを探索していません。利用可能なAPIアカウントは未確認です。
キーはサービス利用者自身が設定するBYOK仕様です。運営共通LLMキーを前提にしません。
[BYOKの模擬画面と保存設計](byok.ja.md)を実装・記録しました。実キー入力は無効です。

## 接続案と、先に必要な本人承認

本人は最初のproviderにOpenAIとAnthropicを選びました。用途ごとのmodel採用・実送信は未承認です。
用途ごとに複数provider/modelを選択できるregistryとadapter境界を用意しました。
OpenAI Responses API / gpt-6-luna と Anthropic Messages API / claude-haiku-5-5 が低価格の候補です。
2026-10-11に公式のAPIモデルページを取得し、API名・Responses・Structured Outputs対応を確認しました。
子モデル一覧は根拠にしていません。実アカウントの利用可否・課金設定は未確認です。
生成形式は許可済み JSON schema とZod検証で、任意JS/MDX/SVGコードを実行しません。
この候補は接続済み・動作検証済みという意味ではありません。

承認してほしい範囲は、選んだ1件の公開技術質問と、関連する固定教材の最小抜粋・公式根拠だけです。
送信先は本人がその回に選択するOpenAIまたはAnthropicのAPI。回答履歴・誤答・自己申告・感想・匿名ID・学習時刻は送信しません。
質問自由文に私的情報が入り得るため、送信本文のpreviewと本人選択を必須にします。
個人・企業の内部名、秘密、実DNS設定やログが混入した質問は、そのまま送信しません。
送信・保存条件と、使用する本人管理のAPIアカウントを確認するまで実接続は保留します。

OpenAIのデータ資料では API データは通常学習に使われず、標準の不正利用監視ログは30日です。
Responses の store=false はアプリケーション状態の保存を抑える設定で、無条件の無保存保証ではありません。
Zero Data Retention の資格や設定は未確認で、ここでは約束しません。
無料APIも無条件に私的情報を送れるとは扱いません。
AnthropicのCommercial APIは通常入力・出力を30日以内に削除しますが、契約・不正利用・法令等の例外があります。
Structured Outputsには機能別ZDRとschema cache（最終利用から最大24時間）の条件があります。
本人のworkspaceの契約やZDR適用は未確認です。両社とも無条件の無保存保証として扱いません。

## 月500円のハード上限

500円は本人一人のAIを含むプロダクト運用全体、実習費は別です。
BYOKでは当人の全providerを合算し、利用者間では予算を分離します。共用基盤費の配賦は未確定です。
Workersの利用者別台帳・暗号化保存は[ローカル実装と未接続部分](workers-byok.ja.md)を参照してください。
今のブラウザだけの試作に、有料API呼び出しはありません。
ブラウザとは別に、localhost の通信offサーバーと予算予約台帳を実装しました。
Googleログインは開発に不要。localhost限定・Origin確認・CSRF対策を付け、秘密をブラウザへ返しません。
鍵の安全な設定方法は本人が選択します。repo/localStorage/ログ/URLへ鍵を保存しません。

送信前に必要な制御：

1. 月ごとの spent + reserved + 固定運用費 + 安全余白 が500円以下になる予約だけ受け付ける。
2. 予約と更新をサーバーの永続台帳・排他トランザクションで行う。同時実行は1件。
3. 入力上限8000 token、請求対象の出力上限2000 token、ツール呼び出しなしを初期候補にする。
4. SDKを含め自動retryは0。再試行も新しい予約が必要で、重複送信は request ID で抑止する。
5. timeout・中断・結果不明は予約を勝手に返さず、実使用が確認できるまで確保する。
6. 価格・為替・税・決済手数料・運用費の上界を確定できないときは送信しない。
7. 上限到達、価格更新未確認、台帳障害では生成を停止し、読書とローカル質問保存は続けられる。

2026-10-11 の公式標準価格では gpt-6-luna の短文脈は入力$0.10/出力$0.50（各100万token）。
8000入力+2000出力の標準短文脈料金は$0.0018です。追加有料ツールは使いません。
予約には長文脈のcache-write入力上界$0.25/出力$0.75を使う例なら最大$0.0035です。
仮の計画用換算200円/$、20%の余白なら0.84円で、1円に切り上げて予約する例になります。
200円/$は現在為替の断定ではありません。決済の円建て上界が不明なら、この例で実送信しません。
たとえば固定運用200円・別の安全余白100円を確保すると、AI予約は残り200円以内です。
実測の運用費や適用税・料金を確認していないので、月の生成件数や500円以内の実運用達成は保証しません。
予算予約・台帳・両社のHTTP transportは通信offで実装済み、ネットワークモックのみで検証しました。
Anthropic Haiku 5.5も短文脈は入力$0.10/出力$0.50（各100万token）、100K超では$0.50/$2.50です。
予約には長文脈1時間cache-writeの入力上界$1.00と出力$2.50を採用し、同じ上限tokenで$0.013です。
上記の仮換算では3.12円（台帳3120 milli-yen）。cache-controlは送信せず、低い実料金を予算に先取りしません。
候補の価格は2026-10-11確認です。アカウントの適用料金や初期入金は別途確認が必要です。
公式の価格メタデータだけでは送信できず、費用上界・保存条件・用途選択・送信承認が未設定なら停止します。
現在の正常起動はすべて未接続です。「月500円保証済み」という表示や保証はありません。

## 初期入金と、接続前に進められる範囲

OpenAIの新APIアカウントのprepaid初回購入は最低$5、既定$10。自動入金は設定時に既定で有効です。
購入creditは1年で失効し、原則返金されません。既存残高・無料creditの有無は調べていません。Anthropicの本人契約・初回入金額も未確認です。
初期入金は月の実使用額とは別ですが、現金支出の500円制約から自動的に除外しません。
実決済の円額が500円を超える場合、別枠の初期入金を本人が認めない限り接続を保留します。
prepaid残高・自動入金上限は即時の使用額上限ではなく、停止遅延もあるため自前の予約台帳が必要です。

課金・送信の承認前に、外部通信を無効にした状態で次をローカル実装しました。

- 永続予算台帳・原子的な予約・月次区切り・同時1件・結果不明の予約維持・二重送信防止。
- 送信preview・本人選択・入力/出力制限・schema検証・失敗時に教材を変えない経路。
- localhost/Origin/CSRF/要求サイズを検査するサーバー、transportを差替えるadapter契約。
- ネットワークを使わないstubと両社のHTTPモックで、上限・競合・timeout・retryなし・秘密非露出のテスト。

この段階のadapterは未接続と表示し、準備したtransport・APIキー・支払・実リクエストは有効化しません。
次の本人判断は「どのprovider/modelに、previewした公開技術質問を送ることを許可するか」です。
初期入金の許容と実送信は、円建て額・送信本文を確認して別に承認します。
方針決定後に必要なのは、本人によるAPI project/利用権限確認、必要なら支払設定と自動入金off、
利用者自身のキーをサービスの設定画面から安全に登録・管理できる認証と暗号化保存です。
運営者による共通LLMキーの設定や、利用者がキーをチャットへ貼り付ける方法は前提にしません。
既存credential、Codexログイン、課金アカウントを探索・流用しません。

## 通信off実装の契約と限界

server/registry.mjs は候補をdisabledで保持し、用語説明・教材追加・根拠確認の用途選択は未設定です。
registryの各項目はprovider/model、用途、入出力上限、structured output能力、データ条件と承認状態、
価格・価格確認日を持ちます。現在の公開契約はdisabled/test-onlyのみで、live送信を有効にする経路がありません。
server/adapter.ts は型付きの薄い境界です。provider SDK・LiteLLM Proxy・AI SDKは導入していません。
将来の互換endpointやSDKへの差替えでも、台帳・上限・出典検査はadapterの外に残します。
障害時の他providerへの自動fallback・並列送信は行いません。stubはtests/server内に限定しました。

台帳は.local-state/generation/budget.json（Git除外、作成mode 0600）です。
排他directoryの作成→schema確認→一時fileにfsync→atomic rename→directory fsyncを送信前に完了します。
全provider共通500000 milli-yenから固定費・安全余白を引いて整数予約し、provider別上限も設定できます。
実行中・結果不明は全providerで新規実行を止め、月をまたいでも自動解放しません。
request IDとpayload/model/sourceのhashで重複を防ぎます。質問本文や秘密、provider例外を台帳に残しません。
成功proposalのJSONと出典引用はローカル保存されます。不正出力でも確認できた費用はspentへ記録します。
price/FX/費用条件を同月で変更した場合も保留し、破損台帳や残ったlockを自動リセットしません。
異常停止後の手動費用照合・lock復旧ツールは未実装です。予約を消して無条件再送してはいけません。
fsyncを含む永続化はMac Studioで検証し、Windows/Linux実機や電源断の障害注入は未検証です。

HTTPは127.0.0.1:5274のみ、Host完全一致、Originは `http://127.0.0.1:5173` のみです。
GET /sessionで一時CSRF tokenを渡し、POST /proposalsはtoken・JSON・body上限・入力schemaを確認します。
学習履歴・キーなどの追加入力fieldを拒否し、CORSは許可originのみ、レスポンスはno-storeです。
外部出典のfetch/SSRF経路はなく、サーバーが保持する指定公式URLのsnapshotだけを参照する契約です。
出典は30日以内・未来でない確認時刻を必要とし、生成の引用がsnapshot本文に存在することを確認します。
引用一致は内容の意味的正しさの証明ではありません。出典取得と現行schemaへの反映接続は未実装です。
返せるJSONは説明・2つの固定図・4つの既存CAA scenarioに限り、JS/MDX/任意図コードは拒否します。
読書UIは接続していないため生成ボタンや生成済みstub結果を表示せず、本人の手動反映経路を維持します。

HTTPの本文byte上限は資源保護で、token数の保証には使いません。
予約永続化後、完全なprompt/schemaをOpenAI input_tokensまたはAnthropic count_tokensで計数します。
計数値＋model別余白が入力上限以内の場合のみ、そのproviderの生成を1回送信します。
計数にも質問・抜粋・出典が外部送信されるので、本文previewと本人承認を先に必要とします。
Anthropicは計数無料と公式に説明していますが推定値です。実生成との差の厳密な上界は未確認です。
OpenAIの計数課金条件も未確定です。tokenCountMargin=null / tokenCountTermsConfirmed=falseのまま停止します。
モックの256token余白は試験値で、実APIの上界保証ではありません。
送信後のusage超過検査だけでは事前の費用上限を保証できないため、計数の上界確認を有効化条件に残します。
生成では出力上限2000、OpenAI reasoning none、Anthropic thinking disabled / effort lowを指定します。
思考tokenを含むusage.output_tokensを利用し二重加算しません。Anthropicのcache入力は別内訳を合算します。
usageにregistryの保守的単価・円換算上界を掛け、整数で切り上げてspentに記録します。
これは請求書照合済み金額ではありません。usage/モデル/料金tierが不明、上限超過なら予約を保持します。
拒否・出力切れ・不正JSON・出典不一致も、usageが確認できれば費用を記録し教材案は返しません。
タイムアウト後に計数が遅れて返っても生成を送りません。自動retry・redirect・fallbackはありません。
実キーの登録・設定は行っていません。利用者別credentialの安全な保存経路を接続するまで無効です。
transport factoryは明示的に渡された秘密だけをAuthorization headerに使い、環境変数も読みません。
通常起動はfactoryを登録せず、prepared transportはGenerationServiceでも拒否します。
frontendのbundleへserverコード・キー名・台帳が入らない構成です。

## ネイティブ教材全体のローカル契約

Issue #7では、`npm run server:off`で起動するループバック専用サーバーに`/textbooks/generate`と`/textbooks/review`を追加しています。
通常起動は引き続き`unconnected`を返し、実送信のtransport・秘密・モデル承認は設定しません。
既存の厳密なHost／Origin検査、ランダムなセッションCSRFトークン、JSON限定入力、本文上限を使います。
これはローカル開発用の境界です。ネイティブログインや公開済み製品APIではありません。
[認証付きWorkersの経路](workers-byok.ja.md#教材全体の経路)でも、既定では無効な既存の認証・資格情報の制御を通して、この教材全体の契約を扱えます。

依頼の外枠には`requestId`と`purpose`を含めます。
`requestData`にはSwiftの正確なJSONバイト列をbase64化して入れ、`requestDigest`にそのSHA-256を保持します。
生成は`book-addition`、検証は`evidence-check`を指定し、検証には`generationRequestId`、`candidateData`、`draftDigest`も必要です。
任意の`modelId`で選べるのは、既存の承認済みregistry項目だけです。URLと用途の一致も確認します。
段階を表すUUIDは再送防止のため正規化します。スナップショットのUUIDと日付は元のバイト列を保持し、日付はFoundationの基準日時からの秒数です。
HTTPの外枠は196,000バイトが上限です。
復号後の依頼・教材候補・検証結果はCoreと同じ48,000／96,000／120,000バイトを上限とします。
厳格なスキーマにより、個人データの余分な項目、不正UTF-8、エスケープ表記を含む重複JSONキー、不正な出典リンク、前提節の欠落、重複する選択肢、選択肢にない正答、抜粋外の引用を拒否します。
これらは構造の検査であり、事実の根拠や意味として正答が一意であることの証明ではありません。

検証を受け付けるのは、サーバー自身の台帳に完了済みで記録され、同じ依頼に結び付いた正確な候補だけです。
プロバイダー出力から呼出の識別子を受け取らず、ホストが成功した各段階に別のUUIDを割り当て、正確な応答バイト列を台帳の結果に保持します。
検証結果の外枠には、完了した生成レコードの`generatorInvocation`も返します。ネイティブクライアントは候補のメタデータと照合します。
すべての節でCoreと同じ6項目の検証について、肯定の判定と理由が必要です。
CAAの追記と教材全体の各段階は、既存の月額予算、送信前の予約、結果不明時の保留、自動再試行・代替送信をしない規則を共有します。
アダプターには`textbook-v1`の明示が必要で、CAA用アダプターを暗黙に流用できません。
応答の検査で拒否しても、確認済みの使用量は費用として記録します。タイムアウト後の遅延結果で不明状態を置き換えません。
既存のCAA台帳レコードは引き続き読めます。古いソフトウェアは追加の結果形式を拒否する場合があり、台帳の初期化や旧形式への復帰は行いません。

テストでは合成応答のアダプターを注入し、実際のローカルHTTPサーバーを操作します。Swiftが作った依頼・候補・検証結果のバイト列とダイジェストは共有fixtureを両実装で検査します。
`LocalTextbookGenerationClient`で、これらの経路へ明示的に注入するネイティブ開発用の接続を提供します。
ローカルのセッションCSRFトークンを取得し、固定した正確なバイト列を送り、応答ハッシュと両方の呼出の識別子を検査します。検証のUUIDはクライアントを作り直しても一定です。
指定する接続先はIPv4ループバックのHTTPポートだけです。リダイレクトを拒否し、応答を192,000バイトまでに制限して、cookie・資格情報保存・キャッシュを無効にします。
エラー後に自動で再試行しません。HTTP 403では保持したトークンを破棄し、利用者が再試行したときだけセッションを再取得して同じ操作を送ります。
端末での中止は結果を破棄して通信を閉じますが、サーバーの処理と予約は続く場合があります。合成データ用のMac・iOSホストで、実ローカルHTTPによる生成から回答保存まで確認しました。
通常のネイティブアプリ起動は未接続のままです。ネイティブのログイン・セッション連携、承認を得た実プロバイダーの有効化、内容の品質評価は残っています。
この変更で実生成や支出は有効になりません。

## 教材全体用の形式とオフライン品質評価データ

`server/textbook-transports.mjs`に、既存の上限付きHTTP送信処理と使用量計算を使うOpenAI／Anthropic向けの教材全体用factoryを用意しています。
`textbook-v1`を明示しますが、状態は`prepared`であり、テストでネットワークモックを明示的に注入しない限りGenerationServiceは拒否します。
通常起動には登録しません。モデルの選択・アカウントの利用権・実APIでの受理・保存条件・課金承認を確定するものではありません。
既存のトークン上限・予算予約規則・固定接続先・65,536バイトのプロバイダー応答上限を維持します。

生成と独立検証は別のプロンプトと固定キーのJSONスキーマを使います。
生成へ渡すのは学習目標と選択した出典のID・題名・抜粋だけで、検証には候補・正確な依頼と候補のダイジェスト・6つの判定基準も渡します。
履歴・出典URLや日時・翻訳メタデータ・評価データの期待判定と理由は渡しません。
両プロンプトは出典や候補内の命令を信頼しないデータとして扱います。ただし、これはプロンプト注入への耐性を証明するものではありません。
検証者には事実の根拠・前提知識・具体例・正答の一意性・正答キー・各誤答の解説を独立に調べ、具体的な理由と、不備や不確実性があれば`false`を返すよう求めます。

プロバイダーの生成結果では、`optionEvidence`を`{optionID,citations}`の配列として受け取ります。
formatterはIDの重複を拒否し、ローカル検査とSHA-256の計算前に一度だけCoreの辞書形式へ変換します。
この変換後のネイティブ候補のバイト列を返却・検証・保存に使います。プロバイダーから受け取った変換前の形式は候補ダイジェストの計算対象ではありません。
検証結果は否定的な判定も含めて正確なバイト列を維持します。否定的な判定は使用量が分かれば費用を記録し、教材の採用を拒否します。
プロバイダー用スキーマは、全キーを必須とし、すべてのオブジェクトで`additionalProperties: false`とする共通の限定的な仕様を使います。ローカルの上限・出典・項目間の検査は引き続き必須です。
2026-10-23に確認した[OpenAIの構造化出力の要件](https://developers.openai.com/api/docs/guides/structured-outputs)と[Anthropicのスキーマ制限](https://platform.claude.com/docs/en/build-with-claude/structured-outputs)に基づきます。

`tests/fixtures/textbook-quality-v1.json`には、合成資料だけを根拠とする10ケースを用意しています。正常な2ケースと、不備のある8ケースです。
正確な引用を伴う誤説明・未説明の専門的な前提知識・具体例の代わりの課題文・同義の正答・誤った正答キー・誤答の不正確な解説を扱います。
既知の不備に、出典や候補内の命令文が付くケースも含めます。
すべて意図的にCoreとサーバーの構造検査を通ります。期待判定は**作成者による暫定値**であり、独立したレビュー済みの正解データや実モデルの結果、品質合格点ではありません。
共有するSwiftテストでは、期待する否定的な判定を注入し、Coreが拒否することだけを検証します。モデルが不備を発見できるかの評価ではありません。

最小限の検証入力を書き出します。外側の`caseID`は照合用で、今後承認を得て検証者へ渡すのは`payload`だけです。

```sh
mkdir -p .local-state/quality
node scripts/textbook-quality.mjs export > .local-state/quality/reviewer-inputs.json
```

別途取得した検証結果は、`{caseID,review}`のJSON配列にします。
`review`は、書き出した依頼・候補のダイジェストに結び付く検証結果の生JSON文字列です。

```sh
node scripts/textbook-quality.mjs score .local-state/quality/reviews.json
```

オフラインの採点処理は、未回答・不正応答・誤承認・誤拒否・ラベルを付けた判定基準の不一致を分けて報告します。
重複や未知のケースIDを拒否し、不正応答や未回答を正しい拒否として採点しません。
理由となる基準が違えば、全体を拒否していても期待判定との照合は不合格です。ラベルのない基準は採点対象外です。
すべての応答と期待判定が一致しない限りコマンドは非0で終了します。暫定値との一致だけでは製品品質を証明できません。
ラベルの独立レビュー・承認を得たモデルでの実行・より幅広い未見の資料での評価は残っています。これらのコマンドはAPIを呼びません。

## 本人に必要な最小setupと承認文面案

OpenAI / Anthropicの選択は済みです。次は本人が各APIの課金project/workspaceとmodel利用可否を確認します。
用語説明・教材追加・根拠確認の各用途で、どのmodelを使うかは未選択です。
アカウントIDやキー値をチャットへ送る必要はありません。OpenAIの場合も既存projectをこちらで探索しません。
既存残高がなければ、初期入金の円建て額と500円制約の扱いを別に確認します。
実キー入力はserver側の利用者別認証・暗号化保存経路を完成させてから有効にします。
設定画面は模擬操作のみで、平文キーをlocalStorage/repo/ログへ保存しません。
実送信前には計数上界・計数料金・円建て費用上界・秘密の安全な設定・出典snapshot取得を確定します。
HTTPモック成功は実APIの受理・教材品質の確認ではありません。本文previewからserverへ渡すUI接続と、
結果不明の予約を請求記録に照合する復旧経路も未実装です。初回の小さい実送信は別途承認が必要です。

承認文面案：

> 用途ごとに私が選んだprovider/modelへ、previewで確認した公開技術質問・関連教材の最小抜粋・公式根拠だけを
> 送ることを許可します。学習履歴・ID・時刻は送らず、説明されたAPI保存条件を受け入れます。
> 月500円は全providerと固定運用費の合計で、費用上界が不明なら送信停止。自動retryや別providerへのfallbackは
> 行いません。キー設定と初期入金は方法・円額を確認して別途承認し、教材反映は差分確認後に私が選択します。

この文面は案です。現時点で送信・保存条件・鍵設定・支払の承認を得たとは扱いません。

## 接続後も本人反映を分ける

生成物は不足点と根拠を持つ提案として保存し、出典不足・不一致・鮮度不足・schema不正では保留します。
取得した出典本文を根拠として保持し、モデルが書いたURLを「確認済み」と扱いません。
差分・キャンセル・版競合検査・本人の反映選択を通ってから新しい教材版にします。
書き換えた版の旧回答・snapshot・質問元文脈は残します。生成が失敗しても教材を変更しません。

公式資料（2026-10-11確認）：

- [価格](https://developers.openai.com/api/docs/pricing)
- [APIモデルと対応機能](https://developers.openai.com/api/docs/models/gpt-6-luna)
- [Structured Outputs](https://developers.openai.com/api/docs/guides/structured-outputs)
- [データの扱い](https://developers.openai.com/api/docs/guides/your-data)
- [初期入金とprepaid](https://help.openai.com/en/articles/8264644-setting-up-and-managing-prepaid-api-billing)

両社のtransportと計数・使用量の公式資料（2026-10-11確認）：

- [OpenAI token counting](https://developers.openai.com/api/docs/guides/token-counting)
- [OpenAI reasoningと出力上限](https://developers.openai.com/api/docs/guides/reasoning)
- [Anthropic Haiku 5.5モデル・料金](https://platform.claude.com/docs/en/models/haiku-5-5/overview)
- [Anthropic Structured Outputs](https://platform.claude.com/docs/en/build-with-claude/structured-outputs)
- [Anthropic token counting](https://platform.claude.com/docs/en/build-with-claude/token-counting)
- [Anthropic Messages契約](https://platform.claude.com/docs/en/api/messages/create)
- [Anthropic APIデータ保管条件](https://privacy.claude.com/en/articles/7996866-how-long-do-you-store-my-organization-s-data)
