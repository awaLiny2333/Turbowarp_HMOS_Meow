/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { Constants } from '../common/Constants';
import { EditorViewModel } from '../viewmodel/EditorViewModel';

/**
 * Bundle 加载失败错误页（避免白屏，FR-011）。
 */
@ComponentV2
export struct ErrorView {
  @Require @Param vm: EditorViewModel = new EditorViewModel();

  build() {
    Column({ space: 16 }) {
      Text('编辑器加载失败')
        .fontSize(20)
        .fontWeight(FontWeight.Bold)
        .fontColor('#ffffff')
      Text(this.vm.errorMessage)
        .fontSize(13)
        .fontColor('#aaaaaa')
        .textAlign(TextAlign.Center)
        .maxLines(6)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ left: 24, right: 24 })
      Button('重试')
        .buttonStyle(ButtonStyleMode.NORMAL)
        .backgroundColor(Constants.THEME_COLOR)
        .fontColor('#ffffff')
        .onClick(() => {
          this.vm.onRetry();
        })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor('#333333')
  }
}
