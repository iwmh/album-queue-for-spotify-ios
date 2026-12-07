# AlbumQueue

AlbumQueueは、気になるアルバムを自分が所有するSpotifyプレイリストにまとめる個人用iPhoneアプリです。SpotifyとMusicBrainzの新譜からアルバムを選べます。「次に聴く」からアクティブなSpotify端末で再生を始め、曲一覧で再生中の曲を確認できます。気に入った曲はSpotifyの標準操作でお気に入りのプレイリストに追加できます。

## 開発環境

| 項目 | 2026-11-30に参照したAppleの正式版 | ビルド・検証に使用したMac |
| --- | --- | --- |
| Xcode | 27.2 | 27.0（27A266a） |
| iOS SDK | 27.2 | 27.0 |
| Swiftコンパイラ | 6.4 | Apple Swift 6.4（swiftlang-6.4.0.34.1） |

最低対応はiOS 27.0、言語モードはSwift 6です。外部パッケージは不要です。[AppleのXcode対応表](https://developer.apple.com/xcode/system-requirements/)

```sh
xcodebuild -version
xcrun swift --version
xcrun --sdk iphoneos --show-sdk-version
open AlbumQueue.xcodeproj
```

## Spotifyの開発者設定

1. Spotify Premiumが有効な本人アカウントで [Spotify Developer Dashboard](https://developer.spotify.com/dashboard) を開き、Web APIを利用するDevelopment Modeアプリを設定します。所有者のPremiumを維持してください。
2. Redirect URIに、用意したHTTPSドメインとコールバックパスを登録します。例は `https://auth.example.com/spotify/callback` です。ホスト、パス、大文字小文字、末尾スラッシュをアプリ設定と一致させます。
3. Dashboardの **User Management** でアクセスを許可するアカウントを確認し、利用者を許可リストに追加します。このアプリの利用者は本人1名です。Spotifyの利用許可とTestFlightの招待は別々に設定します。
4. SpotifyのClient IDを控えます。Authorization Code with PKCEを使うため、Client Secretは不要です。

要求する権限は `playlist-read-private`、`playlist-read-collaborative`、`playlist-modify-private`、`playlist-modify-public`、`user-read-playback-state`、`user-modify-playback-state` です。旧版から更新した場合は、再生に必要な権限を許可するため一度Spotifyに再ログインします。`GET /me` の `account_id` をローカルの接続先に使い、プレイリストの所有者確認にはSpotifyのユーザーIDを使います。個人プロフィールのメールアドレスや購読情報は使用しません。リフレッシュトークンの失効時はアプリから再ログインします。[Development Mode](https://developer.spotify.com/documentation/web-api/concepts/quota-modes) · [Web API移行ガイド](https://developer.spotify.com/documentation/web-api/tutorials/february-2026-migration-guide) · [SpotifyアカウントID](https://developer.spotify.com/documentation/web-api/references/changes/may-2026) · [PKCE](https://developer.spotify.com/documentation/web-api/tutorials/code-pkce-flow) · [トークンの有効期限](https://developer.spotify.com/blog/2026-06-18-refresh-token-expiration)

## ローカル設定と署名

プロジェクト直下で設定例をコピーします。

```sh
cp Configuration/Local.example.xcconfig Configuration/Local.xcconfig
```

`Configuration/Local.xcconfig` を実際の値に置き換えます。

```ini
PRODUCT_BUNDLE_IDENTIFIER = com.yourname.albumqueue
DEVELOPMENT_TEAM = YOUR_TEAM_ID
SPOTIFY_CLIENT_ID = YOUR_SPOTIFY_CLIENT_ID
SPOTIFY_REDIRECT_HOST = auth.example.com
SPOTIFY_REDIRECT_PATH = /spotify/callback
MUSICBRAINZ_CONTACT = you@example.com
```

- `SPOTIFY_REDIRECT_HOST` はHTTPSドメイン名を指定します。`SPOTIFY_REDIRECT_PATH` を含めてDashboardで登録したURLを組み立てます。
- `MUSICBRAINZ_CONTACT` に到達可能なメールアドレスを設定します。アプリは `AlbumQueue/<バージョン> (<連絡先>)` をUser-Agentとして送り、連絡先が未設定の場合はMusicBrainzへの要求を停止します。要求の開始は1秒以上空けます。[MusicBrainz APIの呼び出し頻度](https://musicbrainz.org/doc/MusicBrainz_API/Rate_Limiting)
- Apple Developer Programのチームで固有のBundle IDを登録し、Associated Domainsを有効にします。Xcodeの **AlbumQueue → Signing & Capabilities** で自動署名とチームを確認します。端末向けターゲットのエンタイトルメントは `Configuration/AlbumQueue.entitlements` です。
- ローカル設定、プロビジョニングプロファイル、署名鍵はGit管理対象から除外しています。

## HTTPSコールバックとAASA

1. `Hosting/.well-known/apple-app-site-association` の `YOUR_TEAM_ID.com.yourname.albumqueue` を署名済みアプリのApplication Identifierに置き換えます。通常は `<Team ID>.<Bundle ID>` です。
2. 指定したドメインの `/.well-known/apple-app-site-association` で拡張子を付けずにホストします。HTTPSでリダイレクトなしの `200` を返し、`Content-Type` を `application/json` にします。
3. Cloudflare Workersの静的アセットとして配信する場合は、`Hosting` を公開用フォルダに指定します。標準のURL規則では、`Hosting/index.html` は `/`、`Hosting/spotify/callback/index.html` は末尾に `/` が付く `/spotify/callback/` で配信されます。`SPOTIFY_REDIRECT_PATH` とSpotifyの登録URLにも末尾の `/` を含めます。`Hosting/_headers` はAASAの `Content-Type` を `application/json` に設定します。 [CloudflareのURL規則](https://developers.cloudflare.com/workers/static-assets/routing/advanced/html-handling/) · [Cloudflareのヘッダー設定](https://developers.cloudflare.com/workers/static-assets/headers/)
4. 下記コマンドのホスト名を実際の値に置き換え、オリジンとApple CDNからAASAを取得できることを確認します。AASAの変更後、Apple CDNへの反映を待って実機にアプリを再インストールします。
5. Xcodeで接続したiPhoneを選び、アプリを実行します。初回起動時に **Spotifyにログイン** を押し、認証後にアプリへ戻って新譜が表示されることを確認します。アカウント名は **アカウント** で確認できます。

```sh
curl -i https://auth.example.com/.well-known/apple-app-site-association
curl -i https://app-site-association.cdn-apple.com/a/v1/auth.example.com
```

アプリとAASAは `webcredentials` でコールバックのホストを関連付けます。パスは `ASWebAuthenticationSession.Callback.https(host:path:)` で照合します。[AppleのHTTPSコールバック](https://developer.apple.com/documentation/authenticationservices/aswebauthenticationsession/callback/https(host:path:)) · [Associated Domains](https://developer.apple.com/documentation/xcode/supporting-associated-domains)

## 使い方と更新の復旧

- 初回起動時はSpotifyへのログイン画面が表示されます。先にMusicBrainzを見たい場合は **MusicBrainzの新譜を見る** を選びます。後からアカウント画面でSpotifyにログインできます。
- **新譜**ではSpotifyとMusicBrainzの直近2週間の作品を閲覧できます。「シングル・EPを含む」と「アルバムのみ」を切り替えられ、一覧の一番下までスクロールすると続きが自動で表示されます。右上の虫眼鏡から作品名・アーティスト名やジャンルで検索できます。Spotifyのジャンル検索では、該当する曲の収録作品を表示します。各作品の「＋」で「次に聴く」に追加できます。MusicBrainzで複数のSpotify候補が見つかった場合は、タイトル、発売日、曲数から版を選びます。MusicBrainz一覧はSpotifyへのログイン前でも表示できます。
- **発掘**では、本人所有のSpotifyプレイリストを指定して、曲を収録アルバムごとに表示します。指定はアカウントごとに保存され、右上の「…」→「発掘用プレイリストを変更」から変更できます。公開プレイリストを使うときは、Spotifyの「…」→「他のプレイリストに追加」で曲を自分のプレイリストにコピーします。各行の「＋」を押すと、そのアルバムの全曲が「次に聴く」に入ります。曲数と総再生時間はアルバム全体の値です。[Spotifyでプレイリストの曲をコピーする方法](https://support.spotify.com/jp/article/save-recover-playlists/)
- 発掘一覧は「シングル・EPを含む」と「アルバムのみ」で切り替えられます。「次に聴く」への追加が完了した作品は、発掘用プレイリストに入っているその作品の曲が自動で外れます。確認し終えた範囲を手動で片付けるには、作品の「…」から「このアルバムまで発掘から外す」または「曲を指定してここまで外す」を選びます。手動削除の対象は表示中の範囲です。確認画面では対象の曲数と、現在「次に聴く」にない作品が範囲に含まれるかを確認できます。
- **次に聴く**では、Spotifyのプレイリストに残っている曲をアルバムごとに常に表示します。アルバムをタップすると、現在アクティブなSpotify端末で残りの曲を収録順に再生します。再生中・一時停止中の曲は一覧内に表示します。再生にはSpotify Premiumが必要です。曲順どおりに聴く場合はSpotify側でシャッフルをオフにします。[Spotifyの再生開始](https://developer.spotify.com/documentation/web-api/reference/start-a-users-playback)
- 曲の「…」から「この曲まで外す」、アルバムの「…」から「このアルバムまで外す」を選ぶと、一覧の先頭から選んだ曲またはアルバムの末尾までをまとめて外せます。確認画面に対象の曲数が表示されます。曲だけを外すには「この曲だけ外す」を選びます。外した曲は次にそのアルバムを再生するときにスキップされます。「既存のプレイリストに再接続」または「…」メニューの「接続先のプレイリストを変更」で、本人所有の公開・非公開プレイリストから選べます。接続先がない状態で初めてアルバムを追加すると、Spotifyに専用プレイリスト「次に聴く」を作成します。
- 操作が中断したら「次に聴く」の更新を押します。アプリはSpotifyの曲順と一時保存した更新内容を照合し、分割送信の続きから復旧します。外部編集を検出したときはSpotifyで内容を確認し、必要なら保留中の更新を破棄できます。作成結果が不明なときは、Spotifyで一覧を確認してから再接続または保留解除を選びます。
- Spotify Web APIには条件付きの追加や、同一URIの特定位置だけを削除するための引数がありません。アプリ内で書き込みを直列化し、前後の曲順とスナップショットを照合します。更新直前にSpotifyの別クライアントで同じプレイリストが編集された場合、競合を完全に防ぐことはできません。

Spotifyの曲・作品情報は対応するSpotifyのページを開けます。Spotifyのロゴ素材は公式配布版を使用しています。[Spotifyのデザインガイド](https://developer.spotify.com/documentation/design) · [プレイリスト項目の追加](https://developer.spotify.com/documentation/web-api/reference/add-items-to-playlist) · [プレイリスト項目の削除](https://developer.spotify.com/documentation/web-api/reference/remove-items-playlist)

## 自動テスト

XcodeでiOS 27以降のiPhoneシミュレータを選び、**Product → Test** を実行します。CLIの場合は対象の端末名を置き換えます。

```sh
xcodebuild -project AlbumQueue.xcodeproj -scheme AlbumQueue \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro,OS=27.0' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test
```

- Swift Testingは、ページング、ディスクをまたぐ曲順、100曲単位の更新、重複、削除、応答を失ったときの再開、URI競合、再生制限、HTTP 401・429、MusicBrainzの照合を検証します。
- XCUITestはfixtureで、初回のSpotifyログイン導線、ログイン前のMusicBrainz閲覧、新譜からの追加、曲一覧と再生中の表示、聴き終えた作品の削除、接続先メニューを検証します。XcodeのDebug実行でも起動引数 `-fixture` で同じデータを確認できます。

## 実機での確認とTestFlight

1. 実機のSpotifyアプリに同じ日本のSpotifyアカウントでログインし、曲を再生して端末をアクティブにします。AlbumQueueの「新譜」でAとBを追加し、「次に聴く」で曲が常に表示されることを確認します。Aをタップし、曲が切り替わると再生中の表示が移ることを確認します。
2. SpotifyでAの曲をお気に入りプレイリストに追加します。Bの1曲目で「この曲まで外す」を選び、Aの全曲とBの1曲目を外します。Bをタップして2曲目から再生されることと、Spotifyのお気に入りが残ることを確認します。
3. MusicBrainzで一意、複数版、未確認になる例を試します。SpotifyとMusicBrainzを切り替えて片方の取得エラーがもう一方の閲覧を妨げないことを確認します。
4. [App Store Connect](https://appstoreconnect.apple.com/) の **Apps** でBundle IDが一致するアプリレコードを作成します。Xcodeで **Any iOS Device (arm64)** を選び、**Product → Archive** を実行します。
5. Organizerでアーカイブを選び **Distribute App** に進みます。内部テスト専用なら **TestFlight Internal Only** を選び、署名とビルドを確認してアップロードします。App Store Connectでビルドの処理と、表示された場合は輸出コンプライアンスの入力を完了します。
6. App Store Connectの **TestFlight → Internal Testing** で内部グループを作り、ビルドと本人のApp Store Connectユーザーを追加します。iPhoneのTestFlightで招待を開き、ビルドをインストールします。TestFlightビルドの有効期間は90日です。次回はビルド番号を上げてArchiveします。[内部テスターの追加](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/)

実機認証、Spotify上の再生とお気に入り操作、日本アカウントでの実際の候補照合、署名済みアーカイブとTestFlightは、本人の設定と端末で確認する項目です。

### GitHub Actionsから内部TestFlightにアップロード

GitHubの **Actions → Build and upload to TestFlight → Run workflow** でブランチを `main` にし、未使用のビルド番号を入力します。Xcode 27のGitHubホストランナーで署名付きReleaseアーカイブを作成し、内部TestFlight用としてApp Store Connectにアップロードします。Appleによるビルド処理の後、内部テストグループで利用できます。

初回はGitHubの **Settings → Secrets and variables → Actions** で次の **Repository secrets** を登録します。署名には、AlbumQueueのBundle IDとAssociated Domainsに対応した **App Store Connect** 用のプロビジョニングプロファイルを使います。

| Secret | 入力する値 |
| --- | --- |
| `TESTFLIGHT_XCCONFIG_BASE64` | 実機ビルドに使っている `Configuration/Local.xcconfig` をBase64に変換した値 |
| `IOS_DISTRIBUTION_CERTIFICATE_BASE64` | Apple Distribution証明書と秘密鍵を含む `.p12` をBase64に変換した値 |
| `IOS_DISTRIBUTION_CERTIFICATE_PASSWORD` | `.p12` の書き出し時に設定したパスワード |
| `IOS_PROVISIONING_PROFILE_BASE64` | App Store Connect用の `.mobileprovision` をBase64に変換した値 |
| `APP_STORE_CONNECT_KEY_BASE64` | App Store Connectの **Developer** ロールのチームAPIキー `.p8` をBase64に変換した値 |

同じ画面の **Variables** に `APP_STORE_CONNECT_KEY_ID` と `APP_STORE_CONNECT_ISSUER_ID` を登録します。両方ともApp Store Connectの **Users and Access → Integrations** で確認できます。MacでファイルをBase64に変換し、クリップボードでGitHubの設定画面に渡すには `base64 -i <ファイル> | pbcopy` を使います。

ワークフローでは、配布用の秘密情報を一時ファイルと一時キーチェーンに置き、終了時に削除します。GitHubの実行ログには処理段階と結果を表示します。 [Xcodeの署名情報をGitHub Actionsに設定する](https://docs.github.com/en/actions/how-tos/deploy/deploy-to-third-party-platforms/sign-xcode-applications) · [Appleのビルドアップロード手順](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds)
