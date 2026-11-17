# Tauri + Vanilla TS

This template should help get you started developing with Tauri in vanilla HTML, CSS and Typescript.

## Recommended IDE Setup

- [VS Code](https://code.visualstudio.com/) + [Tauri](https://marketplace.visualstudio.com/items?itemName=tauri-apps.tauri-vscode) + [rust-analyzer](https://marketplace.visualstudio.com/items?itemName=rust-lang.rust-analyzer)

## Build Go core
```powershell
cd src-tauri/go-core
gomobile bind -target=android/arm64 -androidapi 24 -o netcore.aar .
Move-Item -Force netcore.aar ../gen/android/app/libs/
```
