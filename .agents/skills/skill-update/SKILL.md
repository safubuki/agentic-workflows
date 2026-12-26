---
name: skill-update
description: ワークスペース（既定は turtle-skills-neo の親フォルダ）内の各プロジェクトの .agents/skills・.claude/skills・.github/skills・.grok/skills・旧 .agent/skills を収集し、turtle-skills-neo の skills/ へ新規追加・差分更新する。ライブラリ側のほうが新しいスキルは上書きせず、廃止済みスキル（sets/retired.txt）は取り込まない。「スキルアップデート」「スキル更新」「skills update」「turtle-skills-neo 更新」「ワークスペースのスキルを集約」などで発火。
---

# Skill Update

## スキル読み込み通知

読み込んだら 1 行だけ通知する：

> 🔄 **Skill Update を読み込みました** — ワークスペースのスキルを turtle-skills-neo に集約します。

## 概要

`c:\git_home` のようなワークスペース直下の各プロジェクトからスキルを集め、`turtle-skills-neo/skills/` に取り込む。ライブラリは 1 スキル 1 フォルダで、`.agents` / `.claude` / `.github` のミラーは持たない（プロジェクトへ配るときに `setup_script/install-skills.mjs` が作る）。実行ロジックは `scripts/update-turtle-skills.ps1`、選定ルールは [references/merge-policy.md](references/merge-policy.md)。

| 状況 | 動作 |
|---|---|
| ライブラリに無いスキル | 追加する |
| ライブラリのほうが新しい（最終コミットが新しい、または未コミットの編集がある） | **触らない**（`KeptNewerTarget`） |
| プロジェクト側のほうが新しい | ファイル単位で新しい版を取り込む |
| ライブラリの `sets/retired.txt` に載っている | 取り込まない（`SkippedRetired`） |
| ライブラリにしか無いスキル | 削除しない（`TargetOnlySkills`） |

## 手順

### Step 1: ドライラン

スクリプトの場所から `turtle-skills-neo` を自動で見つけ、その親（例: `c:\git_home`）をワークスペースとして走査する。プロジェクト数によっては数分かかる。

```powershell
# turtle-skills-neo 直下で
powershell -ExecutionPolicy Bypass -File skills/skill-update/scripts/update-turtle-skills.ps1
```

別の場所を指定する場合は `-WorkspaceRoot C:\git_home -TargetRoot C:\git_home\turtle-skills-neo`。`-Json` で結果を JSON にできる。

`Added`（新規）、`Updated`（更新）、`KeptNewerTarget`、`SkippedRetired` をユーザーへ報告する。新規スキルがあれば、名前と収集元のプロジェクトを示し、取り込むかどうかを確認する。

### Step 2: 適用

ユーザーが求めた場合だけ、ドライラン後に `-Apply` を付けて実行する。

```powershell
powershell -ExecutionPolicy Bypass -File skills/skill-update/scripts/update-turtle-skills.ps1 -Apply
```

- `skills/` に追加・更新する
- 非採用の差分版は `.skill-variants/{skill}/{hash}/...` に保存する
- `.skills-aggregation-manifest.json` に採用元と差分版を記録する

### Step 3: 検証

```powershell
git status --short skills
powershell -ExecutionPolicy Bypass -File skills/skill-update/scripts/update-turtle-skills.ps1
```

2 回目のドライランで `Added` / `Updated` が 0 に近ければ完了。共通セットに入れるべき新しいスキルがあれば `sets/common.txt` に追記する。

新しいスキルを取り込んだら、`sets/catalog.json` に説明（カテゴリ・ひとこと説明・頼み方の例・専用のプロジェクト）を足して一覧ページを作り直す。説明が無いスキルは警告が出る。

```powershell
node setup_script/build-index.mjs          # index.html を作り直す
node setup_script/build-index.mjs --check  # 説明の不足・frontmatter の破損・ページの古さを確認
```

## スキルを廃止するとき

`skills/<名前>` を削除し、`sets/retired.txt` に名前を追記する。追記しないと、古いプロジェクトに残っているコピーから次回の更新で復活する。`sets/catalog.json` からも消し、`node setup_script/build-index.mjs` を実行する。

## 注意

- `turtle-skills-neo` 自身は収集元から除外する
- プロジェクト固有の overview（例: `turtle-video-overview`）はプロジェクト側が正本。ライブラリで編集した内容は、プロジェクト側にも同じ変更を入れないと、次にプロジェクト側が更新されたときに上書きされる
- 破壊的なリセットや削除は行わない

## 参照ドキュメント

- [references/merge-policy.md](references/merge-policy.md) — 収集範囲、新旧判定、競合ファイルの保存方針
- [scripts/update-turtle-skills.ps1](scripts/update-turtle-skills.ps1) — 収集・差分更新の実行スクリプト
