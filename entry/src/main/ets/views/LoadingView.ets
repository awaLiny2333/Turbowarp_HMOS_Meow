/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

/**
 * 启动加载指示（覆盖在 Web 组件之上，onPageEnd 后隐藏）。 */
@ComponentV2
export struct LoadingView {
  build() {
    Column({ space: 16 }) {
      LoadingProgress()
        .width(64)
        .height(64)
        .color('#ff4d4d')
      Text('正在加载 TurboWarp 编辑器…')
        .fontSize(16)
        .fontColor('#cccccc')
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#333333')
  }
}
