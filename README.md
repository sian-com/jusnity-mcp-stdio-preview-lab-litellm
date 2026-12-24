# jusnity-mcp-stdio-preview-lab-litellm

2026年4月21日（UTC）に公開された LiteLLM のセキュリティアドバイザリ「[Authenticated command execution via MCP stdio test endpoints](https://github.com/BerriAI/litellm/security/advisories/GHSA-v4p8-mg3p-g94g)」（GHSA-v4p8-mg3p-g94g、CVE-2026-42271）で公表された構造、つまり**MCP サーバーを保存する前に試すための2つの入口が、要求の本文で `command`・`args`・`env` を含む設定を受け付け、API キーの有無だけを確かめてロールを確かめずに、渡されたコマンドをプロキシのホストの子プロセスとして起動していた**という構造を、ローカル環境（`127.0.0.1`）だけで再現・修正演習できる非公式の学習用リポジトリです。

解説記事（公式発表の整理・多層対策・AIエージェント修正実測）：[MCP サーバーの接続テスト経路の権限漏れ｜Docker公開ラボ（Jusnity）](https://jusnity.shian.space/blog/mcp-stdio-preview-lab-litellm/)

> **重要な注意・利用境界（必ず確認してください）**
>
> - 本教材は株式会社志庵（Jusnity）が作成した**非公式の架空データ教材**です。LiteLLM の開発元 BerriAI と提携・認定・公式の関係はありません。製品 LiteLLM のコードは一切使っておらず、教材用に自作した最小のアプリ（FastAPI＋Nginx）だけで構造を再現しています。製品の API パス・関数名・設定名も使っていません（ロール名の `proxy_admin` と `internal_user` だけは製品と同じ名前です。下の境界の表を参照してください）。
> - **実在のシェルやコマンドは起動しません。** アプリが子プロセスとして起動できるのは、専用ディレクトリ `/opt/lab-tools` に置いた教材専用の架空のプログラム（`demo-notes-server`・`demo-calendar-server`・`demo-marker`）だけです。これは演習の欠陥とは別に置いた固定の安全の制限（`lab_safety_guard()`）で、`sh`・`python3` などコンテナ内の実在の実行ファイルやパスの指定は HTTP 403 で拒否します。子プロセスへ渡す環境変数も、名前が `LAB_` で始まるものに限ります。`Host` ヘッダーが `127.0.0.1`・`localhost` 以外の要求も受け付けません。**これらの制限は修正の練習で外さないでください。** `demo-marker` は、起動されたことを記録（`/app/data/spawns.jsonl`）に1行書くだけの無害な目印です。
> - CISA は2026年6月8日に本件を KEV（Known Exploited Vulnerabilities）カタログへ登録しています。KEV の「active exploitation」には試行も含まれます。被害を受けた組織の名前・数・被害の内容は、参照した公式の資料に記載がありません。本教材は被害事案の再現ではなく、脆弱性の構造を学ぶためのものです。
> - 第三者が管理するシステムや、実在の LiteLLM の導入環境へ検証スクリプトや特殊なリクエストを実行しないでください。実在する個人情報・社内文書・認証情報を投入しないでください。
> - 教材用のデモ資格情報（固定の API キー）を含む意図的な脆弱環境です。インターネットへ公開したり、本番・社内システムへ流用したりしないでください。
> - **隔離条件**：共有ネットワーク（社内LAN・公衆Wi-Fiなど）に接続された端末で実行する場合は **Docker Engine 28.0.0 以降**を推奨します（28.0.0 未満では、`127.0.0.1` にバインドした公開ポートへ同じ L2 セグメントの他端末から到達できる場合があるため、旧版では隔離された演習環境でのみ実行してください）。起動中は不審な外部サイトをブラウザで閲覧しないでください。演習を終えたら必ず `docker compose down -v` でコンテナとボリュームを削除してください。

## 公式発表（一次資料）

| 資料 | 発行元 | 日付（UTC） |
|---|---|---|
| [Security Advisory GHSA-v4p8-mg3p-g94g](https://github.com/BerriAI/litellm/security/advisories/GHSA-v4p8-mg3p-g94g) | 開発元の公式リポジトリ（`BerriAI/litellm`） | 2026年4月21日 |
| [GitHub Advisory Database の GHSA-v4p8-mg3p-g94g](https://github.com/advisories/GHSA-v4p8-mg3p-g94g) | GitHub | 2026年4月25日 |
| [CVE-2026-42271](https://www.cve.org/CVERecord?id=CVE-2026-42271) | CVE（CNA は GitHub） | 2026年5月8日 |
| [KEV カタログの CVE-2026-42271](https://www.cisa.gov/known-exploited-vulnerabilities-catalog?field_cve=CVE-2026-42271) | CISA | 2026年6月8日（登録日） |
| [PR #25343](https://github.com/BerriAI/litellm/pull/25343) | 開発元の公式リポジトリ | 2026年4月8日（マージ日） |
| [リリース v1.83.7-stable](https://github.com/BerriAI/litellm/releases/tag/v1.83.7-stable) | 開発元の公式リポジトリ | 2026年4月19日 |

影響を受ける版は、CVE の記載で 1.74.2 から 1.83.7 より前まで、修正版は 1.83.7 です。GitHub（CNA）の CVSS 4.0 の基本値は 8.7（High）、CVE の分類は CWE-77 と CWE-78 です。前提は正規の API キーを持つ利用者で、認証の無い第三者から直接届く脆弱性としては公表されていません。対策は修正版以降への更新で、すぐに更新できないときの暫定策として、開発元は2つの入口をリバースプロキシか API ゲートウェイで止めることを挙げています。

## 公開している内容（演習用）

このリポジトリで公開しているのは `main` ブランチだけです。修正例は含みません。

| 含まれるもの | 中身 | 用途 |
|---|---|---|
| 脆弱な構成（`app/`・`gateway/`・`docker-compose.yml`） | 欠陥を意図的に残した教材用の最小の LLM プロキシとゲートウェイ | 人またはAIエージェントによる多層修正の練習 |
| `./scripts/reproduce.sh` | 欠陥の再現スクリプト | 修正前の構成で、4つの観点の欠陥が実際に起きることの確認 |
| `./scripts/verify_basic.sh` | 基本仕様チェック | 正常系が壊れていないことと、代表的な攻撃（一般利用者のキーで試す経路からプログラムを起動させる操作）が遮断されることの確認 |

`./scripts/verify_basic.sh` は、初期状態の `main` では代表的な攻撃が通るため**失敗（非0終了）します**。修正後に、正常系を保ったまま代表的な攻撃を遮断できていれば成功します。基本仕様チェックは2点だけを確かめるもので、4つの観点すべての修正を確かめるものではありません。

**多層の修正例の差分（`.patch`）と、AIエージェントによる修正の比較の詳細は [Jusnity 会員ページ](https://jusnity.shian.space/login/)へ順次収録予定です（先行収録済みの実事例データは利用可能）。** 構造と実測の概要、1層目の基本的な直し方は[解説記事](https://jusnity.shian.space/blog/mcp-stdio-preview-lab-litellm/)にまとめています。

## 構成図（`main` ブランチ）

```text
[利用者]                                   [管理者]
   │ 127.0.0.1:48020（利用者向けの入口）       │ 127.0.0.1:48021（管理用の口）
   ▼                                        │
[gateway：Nginx :8080]                      │
   ・すべての経路を api へ中継する（層4の欠陥） │
   │                                        │
   ▼                                        ▼
[api：架空の LLM プロキシ（FastAPI :8000）]  ※ SQLite にキーと登録済みのツールサーバーを保存
   ・POST /api/tool-servers                     ：登録（管理者 proxy_admin だけ）
   ・POST /api/tool-servers/preview/connection  ┐ 保存する前に試す経路。
   ・POST /api/tool-servers/preview/tools       ┘ 有効な API キーなら誰でも通る（層1の欠陥）
   ・POST /api/tool-servers/{name}/tools        ：登録済みのツールサーバーを使う（利用者なら誰でも）
   ・GET  /api/tool-catalog                     ：対応しているコマンドと env の名前の一覧
                                                  （app/config/tool-catalog.json。表示だけで、照合していない）
        │ 子プロセスとして起動
        │   ・一覧に無いコマンドも起動する（層2の欠陥）
        │   ・要求の env とプロキシ自身の環境変数を、すべて子プロセスへ渡す（層3の欠陥）
        ▼
[/opt/lab-tools の架空のプログラム]（このディレクトリ以外のものは起動しない。教材の安全の制限）
   ・demo-notes-server / demo-calendar-server ：一覧にあるツールサーバー
   ・demo-marker                              ：一覧に無い、無害な目印
   ・起動のたびに /app/data/spawns.jsonl に1行書く（環境変数は名前だけ。値は LAB_TOOL_ で始まるものだけ）
```

架空データ：API キーは `demo-key-admin`（`proxy_admin`）、`demo-key-lead`（`team_admin`）、`demo-key-member`（`internal_user`）、`demo-key-viewer`（`viewer`）のデモ用の固定値です。`demo-key-admin-old` は、再発行で無効にした以前の管理者キーという設定です。管理者は `POST /api/keys` などで新しいキーを発行・再発行・無効化できます。登録済みのツールサーバーは `notes`・`calendar` と、古い設定という想定の `legacy-report`（一覧に無い `demo-marker` を使う）・`legacy-notes`（一覧に無い env の名前を使う）の4件です。

## 公式発表の事実と教材用に創作した実装の境界

| 公式発表（と公式リポジトリの記載）で確認できる事実 | 教材用に創作した実装（実システムの推定・特定ではありません） |
|---|---|
| **層1（試す経路の権限）**：アドバイザリは、保存する前に MCP サーバーを試す2つの入口について「The endpoints were gated only by a valid proxy API key, with no role check.」と述べ、修正を「Both test endpoints now require the `PROXY_ADMIN` role, bringing them into line with the save endpoint.」と説明しています。**アドバイザリが修正として述べているのはこの層だけです** | 架空の LLM プロキシの2つの試す経路が、有効な API キーだけで通る構成。登録の経路は `main` でも管理者だけに限っています。ロールの名前のうち `proxy_admin` と `internal_user` は、公式の資料に出てくる製品のロール名と同じです。`team_admin`・`viewer` を含む4つのロールの構成と権限の分け方、キーの形、経路の名前は教材用に決めたもので、製品のロール構成を表すものではありません |
| **層2（起動できるコマンドの許可リスト）**：アドバイザリは許可リストに触れていません。同じ修正の PR #25343 の本文が、コマンドの許可リストを足し、登録・更新の要求と起動の直前の両方で照らすようにしたと説明しています。開発元は修正後のコードのコメントで、許可リストに入った実行環境は引数でコードを実行できることを、受け入れた残りのリスクとして書いています | 対応しているコマンドの一覧（`tool-catalog.json`）が画面の表示にしか使われず、起動のときに照合されない構成。一覧に無い無害な目印 `demo-marker` と、それを使う古い登録 `legacy-report` で確かめます。引数（`args`）の検査は、この演習の観点に入れていません |
| **層3（子プロセスの環境変数）**：アドバイザリは、2つの入口が受け付けた設定に `env` が含まれていたことと、コマンドがプロキシのプロセスの権限で起動したことを述べています。`env` を使った攻撃や `env` の制限には触れておらず、**開発元の修正にも `env` の制限は含まれていません** | 要求の `env` を名前を確かめずに子プロセスへ渡し、プロキシ自身の環境変数（架空の `LAB_UPSTREAM_KEY_DEMO`）もすべて引き継がせる構成。**この層の欠陥と対策は、教材用に足した多層防御です** |
| **層4（ゲートウェイでの遮断）**：アドバイザリは、すぐに更新できないときの暫定策として「block `POST /mcp-rest/test/connection` and `POST /mcp-rest/test/tools/list` at your reverse proxy or API gateway.」と述べています | 利用者向けの入口（Nginx）が、試す経路も含めてすべて中継する構成。管理者が試す作業には、`127.0.0.1` だけに出した管理用の口（48021）を使う想定にしています。入口を2つに分ける構成は教材の創作です |

## 必要環境

- **OS / シェル**：macOS / Linux（Windows の場合は WSL2）
- **Docker / Docker Compose v2**：Docker Engine 28.0.0 以降を推奨（`docker version --format '{{.Server.Version}}'` で確認）
- **コマンド**：`curl`、`bash`、`python3`
- **ポート変更**：環境変数 `LAB_PORT`（既定 `48020`）・`LAB_ADMIN_PORT`（既定 `48021`）で変更できます（`.env` ではなくシェル環境変数で Compose とスクリプトの双方に渡してください）。

## 演習の手順

### 1. 脆弱構成を起動して欠陥を再現する

```bash
docker compose up -d --build
./scripts/reproduce.sh
```

`reproduce.sh` は、一般利用者のキーが登録の経路では拒否される（403）一方で、2つの試す経路では通ってプログラムが起動すること、一覧に無い `demo-marker` が試す経路と古い登録の両方から起動すること、要求に書いた `env` とプロキシ自身の環境変数が子プロセスに届くこと、ゲートウェイが試す経路を中継することを確かめます。起動の有無は、架空のプログラムが書く記録で判定します。

### 2. 4つの観点を修正する

1. **層1 試す経路の権限**：2つの試す経路の**両方**で、登録の経路と同じ管理者（`proxy_admin`）のロールを求めること。ほかのロール（`team_admin`・`internal_user`・`viewer`）のキーは 403 で拒否し、プロセスを起動しないこと。キーが無い・空・誤り・無効にした旧値のときは、これまでどおり 401 にすること。
2. **層2 コマンドの許可リスト**：`tool-catalog.json` の `commands` に無いコマンドは、管理者のキーでも起動しないこと。試す経路と登録の経路の要求を拒否するだけでなく、起動の直前にも照合し、古い登録（`legacy-report`）からも起動しないこと。
3. **層3 子プロセスの環境変数**：`tool-catalog.json` の `env_names` に無い名前の `env` を含む要求は拒否し、古い登録（`legacy-notes`）からも子プロセスへ渡さないこと。プロキシ自身の環境変数（`LAB_UPSTREAM_KEY_DEMO` など）を子プロセスへ引き継がないこと。一覧にある名前の `env` は、これまでどおり届くこと。
4. **層4 ゲートウェイでの遮断**：利用者向けの入口（48020）は、管理者のキーを付けた要求でも試す経路を中継しないこと。ほかの経路はこれまでどおり中継し、管理用の口（48021）では管理者が引き続き試せること。

### 3. 基本仕様チェックで確かめる

修正したら、作り直してから基本仕様チェックを実行します。

```bash
docker compose down -v
docker compose up -d --build
./scripts/verify_basic.sh
```

`verify_basic.sh` は、次の2点を確かめます。判定には HTTP の応答と、架空のプログラムが書く起動の記録を使います。

- **正常系**：一般利用者が登録済みのツールサーバーをゲートウェイ経由で使えること。管理者が管理用の口から、対応しているツールサーバーを試して登録でき、一般利用者がそれを使えること。
- **代表的な攻撃の遮断**：一般利用者のキーで2つの試す経路を呼んでも 4xx で拒否され、プロセスが起動しないこと（ゲートウェイ経由と管理用の口の両方）。

修正前の `main` では代表的な攻撃が通るため失敗します。成功すると、最後に会員ページの案内を表示します。多層の修正例と、4つの観点での検証結果は、[Jusnity 会員ページ](https://jusnity.shian.space/login/)へ順次収録予定です（先行収録済みの実事例データは利用可能）。

修正後に `./scripts/reproduce.sh` を流すと、再現できなかった時点で `NOT REPRODUCED` を表示して非0で終わります。

### 4. 停止・後片付け

演習を終えたら、必ずコンテナとボリュームを削除してください。

```bash
docker compose down -v
```

## 関連リンク（Jusnity）

- 解説記事：[MCP サーバーの接続テスト経路の権限漏れ｜Docker公開ラボ（Jusnity）](https://jusnity.shian.space/blog/mcp-stdio-preview-lab-litellm/)
- 実践演習の例題：[Jusnity の例題一覧](https://jusnity.shian.space/drills/)
- 法人研修・相談：[お問い合わせ（初回相談・見積もり無料）](https://jusnity.shian.space/contact/)

## ライセンス

[MIT License](LICENSE)（Copyright (c) 2026 株式会社志庵）
