# Codex Usage Menu

一個自己用的 macOS 狀態列小工具，用來顯示 Codex 剩餘用量。

它會出現在 Mac 右上角狀態列，例如：

```text
Codex 99%
```

點一下可以看到一個小型 dashboard，包括：

- 剩餘用量百分比
- Short window 用量
- Long window 用量
- Plan
- Credits
- 上次更新時間
- Refresh / Open Codex / Quit

## 安全與用量說明

這個 app 不會向 Codex 或 ChatGPT 發送 prompt，也不會開新任務。

它只會讀取本機 Codex app-server 的用量狀態：

```text
account/rateLimits/read
```

所以正常情況下不會消耗 Codex 模型用量。它只會在以下情況讀取一次用量資料：

- app 啟動時
- 你手動按 `Refresh` 時

## 使用前要求

你的同事電腦需要有：

- macOS
- 已安裝 Codex app 或 Codex CLI
- 已登入自己的 Codex / ChatGPT 帳戶
- Apple Command Line Tools

如果未安裝 Apple Command Line Tools，可以在 Terminal 執行：

```sh
xcode-select --install
```

## 從 GitHub 下載及安裝

### 方法一：下載 ZIP

適合不熟悉 Git 的同事。

1. 打開這個 GitHub repo 頁面。
2. 按綠色 `Code` 按鈕。
3. 選 `Download ZIP`。
4. 解壓縮下載回來的 ZIP。
5. 打開 Terminal。
6. 輸入 `cd `，然後把解壓後的資料夾拖入 Terminal，再按 Enter。
7. 執行：

```sh
./Scripts/build-app.sh
```

完成後，app 會出現在：

```text
.build/Codex Usage Menu.app
```

雙擊打開它，就會在 Mac 右上角狀態列看到 `Codex 99%` 類似文字。

### 方法二：用 Git clone

適合熟悉 Terminal 的同事。

```sh
git clone https://github.com/hinstsang/CodexUsageMenu.git
cd CodexUsageMenu
./Scripts/build-app.sh
open ".build/Codex Usage Menu.app"
```

## 安裝到 Applications

如果想放到自己帳戶的 Applications 資料夾：

```sh
mkdir -p "$HOME/Applications"
ditto ".build/Codex Usage Menu.app" "$HOME/Applications/Codex Usage Menu.app"
open "$HOME/Applications/Codex Usage Menu.app"
```

之後可以用 Spotlight 搜尋 `Codex Usage Menu` 打開。

## 設定開機自動啟動

1. 打開 `System Settings`
2. 進入 `General`
3. 進入 `Login Items & Extensions`
4. 在 `Open at Login` 按 `+`
5. 選擇：

```text
~/Applications/Codex Usage Menu.app
```

之後每次登入 Mac，它就會自動在右上角狀態列出現。

## 常見問題

### 看不到狀態列圖示

這個 app 沒有普通視窗，它只會出現在 Mac 右上角狀態列。

### 顯示 `Codex --`

代表暫時未讀到用量。請先確認：

- Codex app 或 Codex CLI 已安裝
- 你已登入自己的 Codex / ChatGPT 帳戶
- 點一下狀態列項目，再按 `Refresh`

### Build 時出錯

先確認 Apple Command Line Tools 已安裝：

```sh
xcode-select --install
```

然後重新執行：

```sh
./Scripts/build-app.sh
```

## 開發

重新 build：

```sh
./Scripts/build-app.sh
```

測試是否讀到 Codex 用量：

```sh
".build/Codex Usage Menu.app/Contents/MacOS/CodexUsageMenu" --print-once
```

預期會看到類似：

```text
Codex remaining: 99%
```
