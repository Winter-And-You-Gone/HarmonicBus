/**
 * Settings tab panel (software-level settings only).
 */
import { AppLocale, LocaleStore } from '../common/I18n';
import { AppThemeMode, themeMode } from '../common/ThemeMode';
import {
  Gap,
  HbField,
  HbSelect,
  HbSettingsGroup,
  HbSettingsRow,
  HbSwitch,
} from '../common/Widgets';
import { Colors, Dimens, SettingsSpec, TextSize } from '../common/generated/Theme';
import { StringsTable, ZH } from '../common/generated/Strings';

@Component
export struct SettingsPanel {
  @Prop strings: StringsTable = ZH;
  @Prop locale: AppLocale = AppLocale.Zh;
  @Prop deviceName: string = '';

  onLocaleChange: (locale: AppLocale) => void = () => {};
  onThemeChange: (mode: AppThemeMode) => void = () => {};
  onDeviceNameChange: (value: string) => void = () => {};

  build() {
    Scroll() {
      Column({ space: Gap.md }) {
        // 界面设置：分组标题在卡片外，一项一行。
        HbSettingsGroup({
          title: this.strings.interfaceGroup,
          description: this.strings.interfaceGroupDesc,
        }) {
          Column() {
            HbSettingsRow({
              title: this.strings.language,
              description: this.strings.languageDesc,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbSelect({
                options: [LocaleStore.label(AppLocale.Zh), LocaleStore.label(AppLocale.En)],
                selected: this.locale === AppLocale.Zh ? 0 : 1,
                panelWidth: SettingsSpec.controlWidthWide,
                onSelect: (index: number) => {
                  this.onLocaleChange(index === 0 ? AppLocale.Zh : AppLocale.En);
                },
              });
            }
            HbSettingsRow({
              title: this.strings.theme,
              description: this.strings.themeDesc,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              HbSelect({
                options: [
                  this.strings.themeSystem,
                  this.strings.themeLight,
                  this.strings.themeDark,
                ],
                selected: themeMode() === AppThemeMode.System
                  ? 0
                  : themeMode() === AppThemeMode.Light
                    ? 1
                    : 2,
                panelWidth: SettingsSpec.controlWidthWide,
                onSelect: (index: number) => {
                  const next = index === 0
                    ? AppThemeMode.System
                    : index === 1
                      ? AppThemeMode.Light
                      : AppThemeMode.Dark;
                  this.onThemeChange(next);
                },
              });
            }
          }
          .width('100%');
        }

        // 通用：设备名 + 开机自启。
        HbSettingsGroup({
          title: this.strings.generalGroup,
          description: this.strings.generalGroupDesc,
        }) {
          Column() {
            HbSettingsRow({
              title: this.strings.deviceName,
              description: this.strings.deviceNameDesc,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.strings.deviceNameHint,
                text: this.deviceName,
                onText: (value: string) => {
                  this.onDeviceNameChange(value);
                },
              });
            }
            HbSettingsRow({
              title: this.strings.autoStart,
              description: this.strings.autoStartHint,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              // 尚未实现：与 Flutter 一致显示为禁用开关（令牌几何的 HbSwitch）。
              HbSwitch({ isOn: false, isEnabled: false });
            }
          }
          .width('100%');
        }

        // 两行居中（与 Flutter 的设置页底部一致）。
        Text(this.strings.autoSaveHint)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%')
          .textAlign(TextAlign.Center);
        Text(this.strings.versionFooter)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%')
          .textAlign(TextAlign.Center);
      }
      .width('100%')
      .padding(Dimens.lg)
      .alignItems(HorizontalAlign.Start)
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);
  }
}
