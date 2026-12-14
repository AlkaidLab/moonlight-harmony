/*
 * Moonlight for HarmonyOS
 * Copyright (C) 2024-2025 Moonlight/AlkaidLab
 *
 * This program is free software: you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, either version 3 of the License, or
 * (at your option) any later version.
 */

import { AppNav } from '../common/AppNav';
import { HostWebUiPageParams } from '../common/PageParams';
import { common, Want } from '@kit.AbilityKit';
import { pasteboard } from '@kit.BasicServicesKit';
import { webview } from '@kit.ArkWeb';
import { ComputerInfo } from '../model/ComputerInfo';
import { ComputerManager } from '../service/ComputerManager';
import { AppColors, AppSizes, AppSpacing, AppShadows } from '../common/Theme';
import { buildHostWebUiUrl } from '../utils/HostWebUiUtil';
import { ToastQueue } from '../utils/ToastQueue';
import { Str } from '../common/Str';


@Component
struct HostWebUiPage {
  @StorageProp('topSafeHeight') topSafeHeight: number = 56;
  @State computerName: string = 'Host WebUI';
  @State webUiUrl: string = '';
  @State isLoading: boolean = true;
  @State loadError: string = '';
  @State acceptedSslError: boolean = false;
  @State showAuthDialog: boolean = false;
  @State authHost: string = '';
  @State authRealm: string = '';
  @State authUserName: string = '';
  @State authPassword: string = '';

  private controller: webview.WebviewController = new webview.WebviewController();
  private computerManager: ComputerManager = ComputerManager.getInstance();
  private authHandler: HttpAuthHandler | null = null;

  aboutToAppear(): void {
    this.loadHost();
  }

  onBackPress(): boolean {
    if (this.safeCanGoBack()) {
      try {
        this.controller.backward();
      } catch (_e) {
        // 后退失败按未消费返回键处理，交回系统默认返回行为
        return false;
      }
      return true;
    }
    return false;
  }

  private async loadHost(): Promise<void> {
    const params = AppNav.topParams<HostWebUiPageParams>();
    if (!params?.computerId) {
      this.isLoading = false;
      this.loadError = Str.get($r('app.string.main_webui_no_host_info'));
      return;
    }

    const computer = await this.findComputer(params.computerId);
    if (!computer) {
      this.isLoading = false;
      this.loadError = Str.get($r('app.string.main_webui_host_missing'));
      return;
    }

    this.computerName = computer.name;
    this.webUiUrl = buildHostWebUiUrl(computer);
    if (!this.webUiUrl) {
      this.isLoading = false;
      this.loadError = Str.get($r('app.string.main_webui_no_address'));
    }
  }

  private async findComputer(computerId: string): Promise<ComputerInfo | null> {
    try {
      const computers = await this.computerManager.getComputers();
      return computers.find((item: ComputerInfo) => item.uuid === computerId) || null;
    } catch (_e) {
      return null;
    }
  }

  private safeCanGoBack(): boolean {
    try {
      return this.controller.accessBackward();
    } catch (_e) {
      return false;
    }
  }

  private reload(): void {
    this.isLoading = true;
    this.loadError = '';
    this.acceptedSslError = false;
    this.authHandler = null;
    this.showAuthDialog = false;
    try {
      this.controller.refresh();
    } catch (_e) {
      if (this.webUiUrl) {
        try {
          this.controller.loadUrl(this.webUiUrl);
        } catch (_e2) {
          // 兜底加载也失败：停止 loading 并展示错误面板
          this.isLoading = false;
          this.loadError = Str.get($r('app.string.main_webui_load_failed'));
        }
      }
    }
  }

  private copyUrl(): void {
    if (!this.webUiUrl) {
      return;
    }
    const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, this.webUiUrl);
    try {
      pasteboard.getSystemPasteboard().setDataSync(pasteData);
      ToastQueue.show({ message: Str.get($r('app.string.main_webui_copied')) });
    } catch (_e) {
      ToastQueue.show({ message: Str.get($r('app.string.main_copy_failed')) });
    }
  }

  private async openInBrowser(): Promise<void> {
    if (!this.webUiUrl) {
      return;
    }
    try {
      // getContext 已废弃，改用 UIContext 获取宿主上下文
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const want: Want = { action: 'ohos.want.action.viewData', uri: this.webUiUrl };
      await context.startAbility(want);
    } catch (_e) {
      ToastQueue.show({ message: Str.get($r('app.string.main_webui_browser_failed')) });
    }
  }

  private requestHttpAuth(event: OnHttpAuthRequestEvent): boolean {
    this.authHandler = event.handler;
    this.authHost = event.host;
    this.authRealm = event.realm;
    this.loadError = '';
    this.isLoading = false;
    this.showAuthDialog = true;
    return true;
  }

  private submitHttpAuth(): void {
    if (!this.authHandler) {
      this.showAuthDialog = false;
      return;
    }
    const confirmed = this.authHandler.confirm(this.authUserName, this.authPassword);
    this.authHandler = null;
    this.showAuthDialog = false;
    if (!confirmed) {
      ToastQueue.show({ message: Str.get($r('app.string.main_webui_login_failed')) });
    } else {
      this.isLoading = true;
      this.loadError = '';
    }
  }

  private cancelHttpAuth(): void {
    if (this.authHandler) {
      this.authHandler.cancel();
      this.authHandler = null;
    }
    this.showAuthDialog = false;
    this.loadError = Str.get($r('app.string.main_webui_needs_login'));
  }

  build() {
    NavDestination() {
    Column() {
      this.NavBar()

      if (this.webUiUrl) {
        Stack() {
          Web({ src: this.webUiUrl, controller: this.controller })
            .width('100%')
            .height('100%')
            .javaScriptAccess(true)
            .domStorageAccess(true)
            .mixedMode(MixedMode.None)
            .zoomAccess(true)
            .onPageBegin(() => {
              this.isLoading = true;
              this.loadError = '';
            })
            .onPageEnd(() => {
              this.isLoading = false;
            })
            .onSslErrorEventReceive((event) => {
              this.acceptedSslError = true;
              this.loadError = '';
              event.handler.handleConfirm();
            })
            .onHttpAuthRequest((event) => this.requestHttpAuth(event))
            .onErrorReceive((event) => {
              if (event?.request && !event.request.isMainFrame()) {
                return;
              }
              this.isLoading = false;
              const errorInfo = event?.error;
              const description = errorInfo?.getErrorInfo ? errorInfo.getErrorInfo() : '';
              this.loadError = description || Str.get($r('app.string.main_webui_load_failed'));
            })

          if (this.isLoading) {
            this.LoadingOverlay()
          }

          if (this.loadError) {
            this.ErrorPanel()
          }
        }
        .layoutWeight(1)
        .backgroundColor(AppColors.Background)
      } else {
        this.EmptyState()
      }

      if (this.showAuthDialog) {
        HostWebUiAuthDialog({
          host: this.authHost,
          realm: this.authRealm,
          userName: this.authUserName,
          password: this.authPassword,
          onUserNameChange: (value: string) => {
            this.authUserName = value;
          },
          onPasswordChange: (value: string) => {
            this.authPassword = value;
          },
          onConfirm: () => this.submitHttpAuth(),
          onCancel: () => this.cancelHttpAuth()
        })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(AppColors.Background)
    }
    .hideTitleBar(true)
    .onBackPressed(() => this.onBackPress())
  }

  @Builder
  private NavBar() {
    Row() {
      Button({ type: ButtonType.Circle }) {
        Image($r('app.media.ic_back'))
          .width(20)
          .height(20)
          .fillColor(AppColors.TextPrimary)
      }
      .width(36)
      .height(36)
      .backgroundColor(AppColors.CardBackground)
      .shadow(AppShadows.Small)
      .onClick(() => AppNav.pop())

      Column() {
        Text(this.computerName)
          .fontSize(AppSizes.FontTitle)
          .fontWeight(FontWeight.Bold)
          .fontColor(AppColors.TextPrimary)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })

        if (this.webUiUrl) {
          Text(this.webUiUrl)
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextSecondary)
            .fontFamily('monospace')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      .margin({ left: AppSpacing.Medium, right: AppSpacing.Medium })

      this.IconButton($r('app.media.ic_copy'), () => this.copyUrl())
      this.IconButton($r('app.media.ic_refresh'), () => this.reload())
      this.IconButton($r('app.media.ic_arrow_right'), () => this.openInBrowser())
    }
    .width('100%')
    .height(64)
    .padding({ left: AppSpacing.Large, right: AppSpacing.Large })
    .margin({ top: this.topSafeHeight - 12 })
    .backgroundColor(AppColors.Background)
  }

  @Builder
  private IconButton(icon: Resource, onClick: () => void) {
    Button({ type: ButtonType.Circle }) {
      Image(icon)
        .width(18)
        .height(18)
        .fillColor(AppColors.TextPrimary)
    }
    .width(36)
    .height(36)
    .margin({ left: AppSpacing.Small })
    .backgroundColor(AppColors.CardBackground)
    .shadow(AppShadows.Small)
    .onClick(onClick)
  }

  @Builder
  private LoadingOverlay() {
    Column() {
      LoadingProgress()
        .width(40)
        .height(40)
        .color(AppColors.Primary)
      Text(Str.get($r('app.string.main_webui_opening')))
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)
        .margin({ top: AppSpacing.Medium })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
    .backgroundColor(AppColors.Background)
  }

  @Builder
  private ErrorPanel() {
    Column() {
      Image($r('app.media.ic_host'))
        .width(48)
        .height(48)
        .fillColor(AppColors.Warning)
        .margin({ bottom: AppSpacing.Medium })

      Text(this.loadError)
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextPrimary)
        .textAlign(TextAlign.Center)
        .margin({ bottom: AppSpacing.Medium })

      Text(this.webUiUrl)
        .fontSize(AppSizes.FontCaption)
        .fontColor(AppColors.TextSecondary)
        .fontFamily('monospace')
        .textAlign(TextAlign.Center)
        .margin({ bottom: AppSpacing.Large })

      Row() {
        Button(Str.get($r('app.string.main_retry')))
          .height(40)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextOnPrimary)
          .backgroundColor(AppColors.Primary)
          .borderRadius(AppSizes.RadiusMedium)
          .layoutWeight(1)
          .onClick(() => this.reload())

        Button(Str.get($r('app.string.main_webui_open_external')))
          .height(40)
          .fontSize(AppSizes.FontBody)
          .fontColor(AppColors.TextPrimary)
          .backgroundColor(AppColors.CardBackground)
          .borderRadius(AppSizes.RadiusMedium)
          .layoutWeight(1)
          .margin({ left: AppSpacing.Medium })
          .onClick(() => this.openInBrowser())
      }
      .width('100%')
    }
    .width('88%')
    .padding(AppSpacing.XLarge)
    .backgroundColor(AppColors.Surface)
    .borderRadius(AppSizes.RadiusXLarge)
    .shadow(AppShadows.Medium)
  }

  @Builder
  private EmptyState() {
    Column() {
      Text(this.loadError || Str.get($r('app.string.main_webui_open_failed')))
        .fontSize(AppSizes.FontBody)
        .fontColor(AppColors.TextSecondary)
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  }
}

@Component
struct HostWebUiAuthDialog {
  host: string = '';
  realm: string = '';
  userName: string = '';
  password: string = '';
  onUserNameChange: (value: string) => void = () => {};
  onPasswordChange: (value: string) => void = () => {};
  onConfirm: () => void = () => {};
  onCancel: () => void = () => {};

  build() {
    Stack() {
      Column() {
        Column() {
          Text(Str.get($r('app.string.main_webui_login_title')))
            .fontSize(AppSizes.FontTitle)
            .fontWeight(FontWeight.Bold)
            .fontColor(AppColors.TextPrimary)
            .margin({ bottom: AppSpacing.Small })

          Text(this.realm || this.host)
            .fontSize(AppSizes.FontCaption)
            .fontColor(AppColors.TextSecondary)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .margin({ bottom: AppSpacing.Large })

          TextInput({ placeholder: Str.get($r('app.string.main_username')), text: this.userName })
            .width('100%')
            .height(48)
            .fontSize(AppSizes.FontBody)
            .fontColor(AppColors.TextPrimary)
            .caretColor(AppColors.Primary)
            .placeholderColor(AppColors.TextTertiary)
            .backgroundColor(AppColors.Surface)
            .borderRadius(AppSizes.RadiusMedium)
            .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium })
            .margin({ bottom: AppSpacing.Medium })
            .onChange((value: string) => this.onUserNameChange(value))

          TextInput({ placeholder: Str.get($r('app.string.main_password')), text: this.password })
            .type(InputType.Password)
            .width('100%')
            .height(48)
            .fontSize(AppSizes.FontBody)
            .fontColor(AppColors.TextPrimary)
            .caretColor(AppColors.Primary)
            .placeholderColor(AppColors.TextTertiary)
            .backgroundColor(AppColors.Surface)
            .borderRadius(AppSizes.RadiusMedium)
            .padding({ left: AppSpacing.Medium, right: AppSpacing.Medium })
            .margin({ bottom: AppSpacing.Large })
            .onChange((value: string) => this.onPasswordChange(value))
            .onSubmit(() => this.onConfirm())

          Row({ space: AppSpacing.Medium }) {
            Button(Str.get($r('app.string.main_cancel')))
              .layoutWeight(1)
              .height(44)
              .fontSize(AppSizes.FontBody)
              .fontColor(AppColors.TextSecondary)
              .backgroundColor(AppColors.Surface)
              .borderRadius(AppSizes.RadiusMedium)
              .onClick(() => this.onCancel())

            Button(Str.get($r('app.string.main_sign_in')))
              .layoutWeight(1)
              .height(44)
              .fontSize(AppSizes.FontBody)
              .fontColor(AppColors.TextOnPrimary)
              .backgroundColor(AppColors.Primary)
              .borderRadius(AppSizes.RadiusMedium)
              .onClick(() => this.onConfirm())
          }
          .width('100%')
        }
        .width('88%')
        .padding(AppSpacing.XLarge)
        .backgroundColor(AppColors.Background)
        .borderRadius(AppSizes.RadiusXLarge)
        .shadow(AppShadows.Medium)
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.Center)
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#66000000')
  }
}


@Builder
export function HostWebUiPageBuilder() {
  HostWebUiPage()
}