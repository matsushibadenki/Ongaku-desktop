# Macチャンク同期の基本記録再作成と容量不足 — 2026-11-19

## 対象と変更

ROADMAPのP0「他の保存経路の容量不足後の再復旧」のうち、破損したチャンク基本記録の再作成を対象にした。従来は基本記録を退避先へ移動してから新しい記録を書いていたため、その書き込みが失敗すると元の場所に基本記録がなくなっていた。

`DeviceTransferCheckpointStore.prepare`は破損記録のコピーを保全してから、新しい世代の基本記録を原子的に置き換える。失敗時は元の基本記録・部分音源・旧進捗を保持する。再試行では新しい世代に古い受領情報を引き継がず、各チャンクと完成ファイルのハッシュを検証する。データの書き出し方式は従来の`Data.write(.atomic)`を維持し、基本記録の書き込みだけに障害注入用の依存を追加した。

## 回帰テスト

`ChunkTransferLoadTests.damagedBaseSurvivesReplacementCapacityFailure`は基本記録の書き込みにENOSPCを注入する。破損原本が元の場所と退避先に残り、部分音源と旧進捗が同一であることを検証する。新しいstore・転送IDで再試行し、新世代の進捗ゼロ、不完全ファイルの確定拒否、改変チャンクの拒否、逆順再受信、完成ファイルのSHA-256一致と再読込を確認する。

`swift test --jobs 2 --filter 'ChunkTransferLoadTests|ChunkTransferWorkerTests|DeviceChunkTransferTests'`はビルド成功、29テスト／2 suite成功。実在する対象は`ChunkTransferLoadTests`と`ChunkTransferWorkerTests`で、新規の容量不足回帰も成功した。既存の大量チャンク計測は環境変数を指定していないため実施していない。workerの一時停止・再開・取消・旧形式・ループバック転送の既存回帰を含む。`git diff --check`成功。

## 保証しない範囲

実ディスクの容量不足、外付け・SMB、コピー中や原子的書き込み途中の電源断、署名済みアプリの実通信は未検証。製品iPhoneとのresource互換転送は変更していない。インストール版への反映・配布は実施していない。
