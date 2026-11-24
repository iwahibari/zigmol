# zigmol コマンド一覧

コマンド層（src/cmd）は M2 で実装する。この文書はレジストリから自動生成する予定で、
M2 までは空のままにしておく（docs/SPEC.md §6 に MVP コマンドの仕様がある）。

## 現在（M0）

- コマンドはまだ登録されていない。command タブに入力した文字列は log に `[cmd ]` として記録され、
  「unknown command」が返る。
- GUI 操作（Preset、Background、Colored by、view タブのチップなど）は、将来発行するコマンド文字列を
  `[gui ]` として log に記録する。
