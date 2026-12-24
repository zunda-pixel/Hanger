# Hanger 開発ガイド (エージェント向け)

複数の Mac で Claude Code や Codex を動かし、既存の iOS Simulator を順番に使い回すためのツール。目的と構成は [README.md](README.md) を参照。

## ツール

- **ビルド・テスト**: `swift build --build-tests` と `swift test --skip-build --parallel`。`--skip-build` は、ビルドが失敗していても古い成果物でテストを通すので、ビルドの成功を確かめてから使う。
- **CI**: GitHub Actions (`.github/workflows/ci.yml`) が、PR と main への push で、ビルドとテストを回す。
- **動作の確認**: 端末や daemon の動作を変えたら、`HANGER_HOME` を短い一時ディレクトリに向けて `hangerd` を起動し、実際の `hanger` を操作して確かめる。開発者が使っている `hangerd` には触らない。
- **launchd への登録**: `hanger daemon install` と `uninstall` は開発者の Mac の設定を変えるので、確認のためでも、先に本人の了解を得る。
- **Simulator**: 確認には既存の端末を使い、新しく作らない。ユーザーや別の作業が使用中の端末には触らない。

## 進め方

- タスクは [GitHub Project 10](https://github.com/users/zunda-pixel/projects/10) で管理する。マイルストーンの Issue に、作業を sub-issue としてぶら下げる。作業を始めたら Issue を In Progress に、PR がマージされたら Done にする。
- 始める前に最新の main、関連する Issue と PR を確かめ、同じものがすでに実装されていないかを見る。
- Apple のフレームワーク、Claude Code、Codex、ライブラリの仕様は、現在の公式文書か実際の動作で確かめる。確かめられなかったことは PR に書く。
- 不具合を修正するときは、同じ実装の呼び出し元や似た処理に同種の問題がないかを必ず確認し、回帰テストを足す。回帰テストは、修正前のコードで失敗することも確かめる。
- コードを実装したら、レビュワーエージェントを起動して変更をレビューさせる。手順と観点は [.claude/agents/code-reviewer.md](.claude/agents/code-reviewer.md) (Claude Code では `code-reviewer` エージェント、ほかのクライアントではこのファイルを指示として渡す)。渡すのはコミット範囲や対象ファイルだけにして、自分の見立ては渡さない。指摘はコードで確かめてから直し、採用しないものは理由を残す。ドキュメントだけの変更では不要。
- main には直接 push しない。`feature/`、`fix/`、`chore/`、`docs/` で始まるブランチから PR を作り、`Closes #<番号>` で Issue と紐付ける。push の前にビルドとテストを通す。
- PR を作ったら、`@codex review` とコメントしてレビューを依頼する。指摘はスレッドごとに、直したコミットか採用しない理由を返信する。push したら、再び `@codex review` をコメントする。最新のコミットに対するレビューで指摘がなくなるまで繰り返す。
  - 使用量の上限でレビューできないときは、レビュワーエージェントで同じことを繰り返し、切り替えたことと結果を PR に書く。レビューの未着や失敗を「指摘なし」とみなさない。
- PR は squash merge される。main にはコミットメッセージが残るので、変更の理由はコミットメッセージにも書く。変更を足したら、PR の本文も更新する。
- 前の PR の上に積むときは、GitHub の stacked PR を使う。base を 1 つ下の PR のブランチにして、下から順に stack へ登録する (`gh stack`、または REST API の `/repos/{owner}/{repo}/stacks`)。stack は履歴が一直線でないとマージできないので、merge commit を作らない。
- マージは所有者が行う。所有者に頼まれたときは、最新のコミットに指摘がないことを確かめてからマージする。stack は、指定した PR とその下がまとめてマージされる。
- 実行していない検証を、成功と書かない。
- OS、ライブラリ、エージェントの CLI の不具合をワークアラウンドで避けたときは、Issue に残し、`workaround` ラベルを付ける (何を避けたか、どう避けたか、外せる条件)。Issue の番号は、コミットログと PR の本文に書く。PR から自動で閉じる書き方はしない。

## 記述の責務

- コードには How: 実装の方法を、コードの構造、名前、処理で表す。
- テストコードには What: 期待する振る舞いと、保証する結果を書く。テストコードにはコメントを書いてよい。
- コミットログには Why: 変更が要る理由と、解決する問題を書く。ほかの案を採らない理由、守る制約、ワークアラウンドの Issue の番号 (Why not) も、コミットログと PR の本文に書く。
- テスト以外のコードには、コメント (`//`、`/* */`、`///`) を書かない。補いたくなったら、名前と構造で表せないかを考え、表せないことはコミットログと PR に書く。
- README とコマンドの出力は英語、Issue、PR、コミットログ、この文書は日本語で書く。

## 設計

- **中央のサーバーを置かない。** 各 Mac の `hangerd` が、その Mac のセッション、Simulator、ビルド枠の唯一の持ち主になる。CLI とアプリは手元の `hangerd` とだけ話し、他の Mac へは `hangerd` が中継する。
- **`hangerd` に接続できる相手は、任意のコマンドを実行できる。** ローカルの socket は本人だけが入れるディレクトリに置く。他の Mac からの接続は、ペアリングと相互認証を済ませたものだけを受け付ける。つなぐのは LAN と Tailscale だけで、公開インターネットでは待ち受けない。
- **Simulator を新しく作らない。** 既存のものを貸し出す。Hanger が起動していない Simulator は止めない。Simulator を消さない。
- **クライアントが切断しても、セッションは続く。**
- 通信には Network.framework を使う。Unix socket、TLS、Bonjour を 1 つの仕組みで扱うため。
- 保存先は必ず `HangerPaths` から得る。1 台の Mac で `hangerd` を複数並べられるようにするため。

## コード

- 不具合を修正するときは、まず処理を削るか、既存の処理を簡潔に置き換えて解決できないか検討する。追加が必要なら、解決に必要な最小限にする。
- Swift 6.4、Xcode 27.3 以降、macOS 27 以降。古い OS 向けの分岐は書かない。
- 2 つ以上のパラメーターを持つ関数・イニシャライザーの宣言は、パラメーターを 1 つずつ改行して書く。
- デフォルトの Actor 分離は nonisolated (`.defaultIsolation(nil)`)。画面を扱う型には `@MainActor` を明示し、重い処理は `@concurrent` に逃がす。`@unchecked Sendable` で警告を消さない。
- `Package.swift` の `swiftSettings` で警告をエラーにしている。
  - `InternalImportsByDefault` なので、公開 API に出す型のモジュールは `public import` する。
  - `strictMemorySafety` なので、ポインターを扱う式には `unsafe` を付ける。安全な書き方があれば、そちらを使う。
- 機能はライブラリのターゲットに置き、実行ファイルのターゲットは引数の解釈と端末の表示だけにする。ターゲットの役割は README の表を参照。
- 自前で書く前に、標準ライブラリ、Apple のフレームワーク、依存しているライブラリに使えるものがないか見る。依存ライブラリは、使う機能と同じ PR で足す。
- Private API を使うときは [ApplePrivateAPI](https://github.com/zunda-pixel/ApplePrivateAPI) の宣言を使う。必要な API が未収録なら、ApplePrivateAPI に追加し、Hanger の依存を更新して使う。このリポジトリに宣言を直接書かない。
- Mac アプリは AppKit だけで作る。SwiftUI は使わない。`import SwiftUI` も、`NSHostingController` や `NSHostingView` で SwiftUI の View を載せることもしない。
- エラーを握りつぶさない。利用者に見せるエラーには、何が起きたかと、次に何をすればよいかを書く。
- アプリの画面に出す日時、数、データの大きさは、文字列をつないで組み立てず `FormatStyle` を使い、端末の設定に従わせる。

## テスト

- 開発者の環境に触れない。`HANGER_HOME`、`HOME`、`ZDOTDIR` を一時ディレクトリに向け、シェルの設定、実際の Simulator の状態、エージェントの CLI の有無に依存させない。エージェントの代わりには `/bin/sh` を使う。
- socket のパスは 103 バイトまでなので、`/tmp` の下の短い場所に作り、終わったら消す。
- 起動したプロセスを残さない。止めるのは、自分が起動したものだけにする。

## セキュリティ

- 公開リポジトリなので、トークン、個人情報、社内の情報、private リポジトリの内容を、コード、Issue、PR、テストデータに残さない。
- セッションの入出力には秘密情報が含まれうる。ログに書かない。
- 脆弱性は公開の Issue に書かず、所有者に直接知らせる。
- GitHub Actions では、外部の Action を完全なハッシュで固定し、`# v1.2.3` のようにバージョンを添える。`permissions` は最小にし、`actions/checkout` には `persist-credentials: false` を付ける。`pull_request_target` で PR のコードを実行しない。
