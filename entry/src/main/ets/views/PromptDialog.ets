/*
 * Copyright (c) 2026 TurboWarp HarmonyOS 移植工程
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 */

import { Constants } from '../common/Constants';

/**
 * 原生输入对话框（Web 页面 window.prompt 的接管实现）。
 * 供 Index.ets onPrompt 使用：确认回传输入值，取消/关闭回传取消。
 */
@CustomDialog
export struct PromptDialog {
  controller?: CustomDialogController;
  /** 提示文案（Web prompt 的 message） */
  message: string = '';
  /** 默认输入值（Web prompt 的 defaultValue） */
  defaultValue: string = '';
  /** 确认回调（参数为用户输入值） */
  onConfirm: (value: string) => void = (value: string) => {
  };
  /** 取消回调 */
  onCancel: () => void = () => {
  };
  @State inputValue: string = '';

  aboutToAppear(): void {
    this.inputValue = this.defaultValue;
  }

  build() {
    Column({ space: 12 }) {
      Text(this.message)
        .fontSize(15)
        .fontColor('#333333')
        .textAlign(TextAlign.Center)
        .width('100%')
      TextInput({ text: this.inputValue })
        .onChange((value: string) => {
          this.inputValue = value;
        })
        .defaultFocus(true)
        .width('100%')
      Row({ space: 12 }) {
        Button('取消')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor('#666666')
          .onClick(() => {
            this.controller?.close();
            this.onCancel();
          })
        Button('确定')
          .buttonStyle(ButtonStyleMode.TEXTUAL)
          .fontColor(Constants.THEME_COLOR)
          .onClick(() => {
            const v: string = this.inputValue;
            this.controller?.close();
            this.onConfirm(v);
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.End)
    }
    .padding(20)
    .width('90%')
  }
}
