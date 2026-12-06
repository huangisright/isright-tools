# 麻新 BC-1000 iOS 離線獨立版（支援 iPhone 7／iOS 14.0+）

將通過審查與實車驗證的 `mashin-charger/index.html` 完整內建於 iOS App 中，並透過原生 `CoreBluetooth` 注入 `navigator.bluetooth` 與剪貼簿橋接：

- **100% 離線可用**：車庫、地下室沒有 Wi-Fi 或行動網路也能直接開啟操作。
- **支援舊款 iPhone 7**：鎖定 `arm64`、`iOS 14.0+`（涵蓋 iPhone 7 最高系統 iOS 15.8.x 及新款 iPhone）。
- **功能與防呆完全同步**：每次修改 `mashin-charger/index.html` 推送上 GitHub 時，GitHub Actions 會自動同步最新網頁並重新產出 `MashinBC1000-iOS.ipa`。
- **連線中螢幕常亮**：藍牙連線期間自動暫停螢幕休眠（方便觀察充電電流與 30 秒啟動壓降監測），斷線或退至背景即自動恢復省電。

---

## 一、直接下載最新 `.ipa` 安裝檔

GitHub Actions 編譯完成後，可直接在 Releases 下載單一 `.ipa` 檔（免解壓縮）：

- **最新 `.ipa` 直連下載**：`https://github.com/huangisright/isright-tools/releases/download/mashin-bc1000-ios/MashinBC1000-iOS.ipa`
- **Releases 頁面**：`https://github.com/huangisright/isright-tools/releases/tag/mashin-bc1000-ios`

---

## 二、安裝到 iPhone 7 的步驟（Mac 免裝 Xcode）

### 方法 A：使用 Sideloadly（一般未改機 iPhone 7 最簡單做法）

1. 在 Mac 下載並開啟免費簽章工具 **[Sideloadly](https://sideloadly.io/)**。
2. 用 Lightning 傳輸線將 **iPhone 7** 接上 Mac（手機若跳出「要信任這部電腦嗎？」請點 **信任**）。
3. 把下載好的 **`MashinBC1000-iOS.ipa`** 拖進 Sideloadly 左上角 IPA 方框。
4. 在 `Apple ID` 欄位輸入您的 Apple ID（免費帳號即可），按下 **Start** 完成簽章與安裝。
5. **首次開啟前信任憑證**（iOS 15 路徑）：
   - 打開 iPhone 7 **「設定 → 一般 → VPN 與裝置管理」**（或「描述檔與裝置管理」）。
   - 點選您的 Apple ID 開發者項目 → 點 **「信任」**。
   - 若 iOS 16 以上機型另需在「設定 → 隱私權與安全性 → 開發者模式」開啟開發者模式（**iPhone 7 的 iOS 15 免開開發者模式**）。
6. 回桌面點開 **「麻新 BC-1000」**，首次跳出藍牙權限請點 **「好／允許」** 即可連線！

> **免費 Apple ID 7 天簽章提醒**：Apple 對免費帳號側載的 App 設有 7 天憑證效期（Sideloadly 預設勾選 Wi-Fi 自動重簽，只要手機與 Mac 在同一個 Wi-Fi 且 Sideloadly 背景常駐即可自動續簽；若過期打不開，插線再按一次 Start 即可恢復）。
>
> **補充**：若您的舊 iPhone 7（iOS 14.0–15.8.x）已安裝 TrollStore，直接用 iPhone 打開此 `.ipa` 匯入 TrollStore 即可永久安裝免重簽；或者也可以直接在 iPhone 7 的 App Store 安裝免費的 `Bluefy` 瀏覽器搭配網頁版作為免重簽備案。

---

## 三、本機開發與自動測試

```bash
# 同步最新 ../index.html 與產生 AppIcon 圖示
python3 mashin-charger/ios/scripts/prepare_assets.py

# 執行 WebBLE 橋接端對端模擬測試
node mashin-charger/ios/scripts/test_webble_bridge.cjs
```
