# Scan Studio 0.2.2 — Apple Silicon Mac用ローカル3Dスキャン

写真フォルダまたは動画から、Apple RealityKit Object Captureでテクスチャ付き3Dメッシュを生成するSwiftUIアプリです。クラウドAPI・Blender・Pythonは不要です。Gaussian Splattingではありません。

## インストール

- [GitHub Releases](https://github.com/tsdesignltd/3D_SCAN/releases) から `ScanStudio_0.2.2_macOS_arm64.dmg` を取得（ビルド成功後に公開）。
- DMGを開き、Scan Studio.appをApplicationsへドラッグ。macOS 14以上・Apple Silicon専用です。
- Appleによる公証はしていません（ad-hoc署名）。初回起動がGatekeeperに阻止された場合は、配布元を確認のうえ、macOSの「システム設定 > プライバシーとセキュリティ」に当該アプリの許可が出る場合に限り利用してください。セキュリティ機能を全体で無効にする必要はありません。

## 操作

1. 写真フォルダ（JPEG、HEIC、PNG、TIFF）またはMOV/MP4/M4Vを選択またはドラッグ。
2. 「3Dメッシュを生成」。保存先の事前指定は不要です。生成結果はアプリの一時領域に置かれ、プレビューに表示されます。
3. アプリ内でプレビューし、USDZ/OBJ/STLの保存形式を選んで「保存…」を押し、保存先フォルダを選択します。選択した場所に新規Scanフォルダを作成します。任意にX/Y/Zの実測寸法（mm）を指定するとOBJ/STLを均一スケールします（USDZは元のまま）。未保存のプレビューはアプリの終了前に必ず保存してください。
4. OBJはメートル、STLはmm、座標軸は元のSceneKitシーンを維持します。OBJ/STLは形状のみで、テクスチャ付きデータはUSDZを使用してください。
5. mesh-report.txtで三角形数・頂点数・寸法を確認。穴埋め、自己交差・壁厚の診断や閉形状の保証はありません。3Dプリント前にスライサーで確認してください。

## 撮影

対象を固定し、周囲を高さを変えて3周（60〜120枚目安・隣接画像約70%以上重複）。反射・透明・無地の物体は復元困難です。拡散照明を使用してください。寸法精度は実測で確認し、精密な機械設計・強度部品の製造にそのまま使用しないでください。

## 開発者向け

Mac（Apple Silicon、macOS 14以上）でXcode Command Line Toolsを用意し、リポジトリ直下で実行。

```bash
swift test --arch arm64
bash build.sh --open
bash make_dmg.sh
```

DMGは `dist/ScanStudio_0.2.2_macOS_arm64.dmg`。GitHub ActionsもmacOS arm64ランナーでテスト、ビルド、署名検証、DMG作成・検証を行い、成功時にReleasesへ登録します。

### 制約

- Object Capture実行・写真からの復元・実機UI・実際のUSDZインポートは別途実機確認が必要です。
- ネイティブ書き出しは三角形（およびtriangle strip）の形状を扱います。非対応形式はエラーを表示します。OBJ/STLにテクスチャは含みません。
- 旧版v0.1のZIPとBlender変換スクリプトは履歴として残していますが、現行ビルドでは使用しません。
