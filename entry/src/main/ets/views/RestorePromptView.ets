/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { Constants, TextUtils } from '../common/Constants';
import { RestorePointInfo } from '../model/BridgeProtocol';
import { EditorViewModel } from '../viewmodel/EditorViewModel';

/**
 * 启动恢复提示（US5）：展示 native 沙箱恢复点列表，
 * 用户可确认恢复某份快照，或放弃并清理全部。
 */
@ComponentV2
export struct RestorePromptView {
  @Require @Param vm: EditorViewModel = new EditorViewModel();
  @Require @Param points: RestorePointInfo[] = [];

  build() {
    Column({ space: 14 }) {
      Text('检测到未保存的工作')
        .fontSize(18)
        .fontWeight(FontWeight.Bold)
        .fontColor('#222222')
      Text('应用上次异常退出。选择要恢复的自动保存快照：')
        .fontSize(13)
        .fontColor('#555555')
        .textAlign(TextAlign.Center)

      List({ space: 8 }) {
        ForEach(this.points, (item: RestorePointInfo) => {
          ListItem() {
            Row({ space: 10 }) {
              Column({ space: 2 }) {
                Text(TextUtils.formatTimestamp(item.timestamp))
                  .fontSize(14)
                  .fontColor('#222222')
                Text(this.describeSize(item.size))
                  .fontSize(11)
                  .fontColor('#888888')
              }
              .alignItems(HorizontalAlign.Start)
              Blank()
              Button('恢复')
                .buttonStyle(ButtonStyleMode.NORMAL)
                .backgroundColor(Constants.THEME_COLOR)
                .fontColor('#ffffff')
                .onClick(() => {
                  this.vm.onRestoreConfirmed(item.id);
                })
            }
            .width('100%')
            .padding(12)
            .backgroundColor('#ffffff')
            .borderRadius(10)
          }
        }, (item: RestorePointInfo) => item.id)
      }
      .height(220)
      .width('100%')

      Button('放弃并继续（清理恢复点）')
        .buttonStyle(ButtonStyleMode.TEXTUAL)
        .fontColor(Constants.THEME_COLOR)
        .onClick(() => {
          this.vm.onRestoreDeclined();
        })
    }
    .padding(20)
    .backgroundColor('#f5f5f5')
    .borderRadius(16)
    .shadow({ radius: 24, color: '#66000000', offsetY: 8 })
  }

  private describeSize(size: number): string {
    if (size < 1024) {
      return size + ' B';
    }
    if (size < 1024 * 1024) {
      return (size / 1024).toFixed(1) + ' KB';
    }
    return (size / 1024 / 1024).toFixed(1) + ' MB';
  }
}
