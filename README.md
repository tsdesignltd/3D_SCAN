# Scan Studio 0.3.0 — Apple Silicon Mac用ローカル3Dスキャン

写真フォルダまたは動画から、Apple RealityKit Object Captureでテクスチャ付き3Dメッシュを生成するSwiftUIアプリです。通常モードではクラウドAPI・Blender・Pythonは不要です。AI画像補完モードはGoogle Gemini APIを利用します。Gaussian Splattingではありません。

## インストール

- [GitHub Releases](https://github.com/tsdesignltd/3D_SCAN/releases) から `ScanStudio_0.3.0_macOS_arm64.dmg` を取得（ビルド成功後に公開）。
- DMGを開き、Scan Studio.appをApplicationsへドラッグ。macOS 14以上・Apple Silicon専用です。
- Appleによる公証はしていません（ad-hoc署名）。初回起動がGatekeeperに阻止された場合は、配布元を確認のうえ、macOSの「システム設定 > プライバシーとセキュリティ」に当該アプリの許可が出る場合に限り利用してください。セキュリティ機能を全体で無効にする必要はありません。

## 操作

1. 写真1枚、写真フォルダ（JPEG、HEIC、PNG、TIFF）またはMOV/MP4/M4Vを選択またはドラッグ。
2. 「3Dメッシュを生成」。保存先の事前指定は不要です。生成結果はアプリの一時領域に置かれ、プレビューに表示されます。
3. アプリ内でプレビューし、USDZ/OBJ/STLの保存形式を選んで「保存…」を押し、保存先フォルダを選択します。選択した場所に新規Scanフォルダを作成します。任意にX/Y/Zの実測寸法（mm）を指定するとOBJ/STLを均一スケールします（USDZは元のまま）。未保存のプレビューはアプリの終了前に必ず保存してください。
4. OBJはメートル、STLはmm、座標軸は元のSceneKitシーンを維持します。OBJ/STLは形状のみで、テクスチャ付きデータはUSDZを使用してください。
5. mesh-report.txtで三角形数・頂点数・寸法を確認。穴埋め、自己交差・壁厚の診断や閉形状の保証はありません。3Dプリント前にスライサーで確認してください。

## AI画像補完（Nano Banana 3）
- 「AI画像補完」をONにし、[Google AI Studio](https://aistudio.google.com/apikey)で取得したAPIキーを設定します。キーはmacOSキーチェーンに保存します。Google側で課金設定・モデル利用権限が必要です。
- 写真1枚から開始でき、写真フォルダも利用できます（ファイル名順に最大4枚をGoogleへの参照画像として送信し、元写真はすべて復元に使用します）。
- 12・18・24枚の角度補完を選択し、送信・料金の確認後に実行します。1K画像出力の料金目安は1枚$0.0336。入力・推論などの料金は別途。出力は1回のAPI呼び出しにつき1枚を要求し、自動再試行は行いません。
- 補完後はローカルのObject Captureで3Dメッシュ生成を試みます。生成画像の角度や形状が矛盾すると復元が失敗することがあります。実測・設計精度は保証されません。
- 「補完画像」で一時フォルダを確認でき、「補完画像を入力に使用」で通常の復元モードに切り替えられます。必要な補完画像は一時フォルダから別の場所にコピーしてください。
- Google APIへの実送信はAPIキーを設定した実機で確認してください。テストはリクエスト構造・応答解析などを検証します。

## 撮影

対象を固定し、周囲を高さを変えて3周（60〜120枚目安・隣接画像約70%以上重複）。反射・透明・無地の物体は復元困難です。拡散照明を使用してください。寸法精度は実測で確認し、精密な機械設計・強度部品の製造にそのまま使用しないでください。

## 開発者向け

Mac（Apple Silicon、macOS 14以上）でXcode Command Line Toolsを用意し、リポジトリ直下で実行。

```bash
swift test --arch arm64
bash build.sh --open
bash make_dmg.sh
```

DMGは `dist/ScanStudio_0.3.0_macOS_arm64.dmg`。GitHub ActionsもmacOS arm64ランナーでテスト、ビルド、署名検証、DMG作成・検証を行い、成功時にReleasesへ登録します。

### 制約

- Object Capture実行・写真からの復元・実機UI・実際のUSDZインポートは別途実機確認が必要です。
- ネイティブ書き出しは三角形（およびtriangle strip）の形状を扱います。非対応形式はエラーを表示します。OBJ/STLにテクスチャは含みません。
- 旧版v0.1のZIPとBlender変換スクリプトは履歴として残していますが、現行ビルドでは使用しません。
