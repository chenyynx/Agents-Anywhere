import SwiftUI

/// 冲突 sheet：保存时设备上的文件已经被改过，让用户决定留哪一份。
///
/// 状态与动作都由调用方持有：这里只渲染 `WikiEditConflict`，把四个选择
/// 交回闭包。设备版本消失时只剩「另存副本 / 放弃」——覆盖和改用设备版本
/// 都失去了对象。
struct WikiConflictSheet: View {
    let conflict: WikiEditConflict
    let isResolving: Bool
    let errorText: String?
    var onKeepMine: () -> Void
    var onUseDevice: () -> Void
    var onSaveCopy: () -> Void
    var onCancel: () -> Void

    @Environment(\.colorScheme) private var scheme

    private var hasDevice: Bool { conflict.device != nil }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    deviceSection
                    if let errorText {
                        errorRow(errorText)
                    }
                    if isResolving {
                        resolvingRow
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, WikiStyle.inset)
                .padding(.top, 12)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .background(WikiStyle.background(scheme).ignoresSafeArea())
            .safeAreaInset(edge: .bottom) { actionBar }
            .navigationTitle(String(localized: "文件已更新"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar(disabled: isResolving) { onCancel() }
            }
            .animation(.easeInOut(duration: 0.18), value: isResolving)
        }
        .appSheetPresentation(.expanded)
        .interactiveDismissDisabled(isResolving)
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(WikiStyle.accentSoft(scheme))
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(WikiStyle.accent)
            }
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)

            Text(String(localized: "设备上的这篇笔记在你编辑时被改过。选择保留哪一份。"))
                .font(WikiStyle.font(14))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Device copy

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(String(localized: "设备上的版本"))
                .font(WikiStyle.mono(10))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .padding(.leading, 4)

            Group {
                if let device = conflict.device {
                    deviceRow(device)
                } else {
                    missingDeviceRow
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                WikiPaperCard(
                    scheme: scheme,
                    ruled: false,
                    grain: true,
                    ambientShadow: false
                )
            }
        }
    }

    private func deviceRow(_ device: WikiNote) -> some View {
        let relativeModified = device.modified.formatted(.relative(presentation: .named))
        return HStack(spacing: 10) {
            Image(systemName: "doc.text")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(WikiStyle.secondary(scheme))
                .frame(width: 30, height: 30)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(WikiStyle.chip(scheme))
                }
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(String(localized: "修改于 \(relativeModified)"))
                    .font(WikiStyle.font(14, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)

                Text(
                    String(
                        format: String(localized: "%lld 字符"),
                        Int64(device.content.count)
                    )
                )
                    .font(WikiStyle.mono(10.5))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.8))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    private var missingDeviceRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "questionmark.folder")
                .font(.system(size: 15, weight: .regular))
                .foregroundStyle(WikiStyle.amber(scheme))
                .frame(width: 30, height: 30)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(WikiStyle.chip(scheme))
                }
                .accessibilityHidden(true)

            Text(String(localized: "设备上的文件已被移走或删除"))
                .font(WikiStyle.font(13.5))
                .foregroundStyle(WikiStyle.ink(scheme).opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Status rows

    private func errorRow(_ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(WikiStyle.rose(scheme))
                .accessibilityHidden(true)
            Text(text)
                .font(WikiStyle.font(12.5))
                .foregroundStyle(WikiStyle.rose(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
        .transition(.opacity)
    }

    private var resolvingRow: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
                .tint(WikiStyle.accent)
                .accessibilityHidden(true)
            Text(String(localized: "正在处理…"))
                .font(WikiStyle.font(12.5))
                .foregroundStyle(WikiStyle.secondary(scheme))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .transition(.opacity)
    }

    // MARK: - Actions

    private var actionBar: some View {
        VStack(spacing: 10) {
            if hasDevice {
                WikiPrimaryButton(
                    title: String(localized: "保留我的（覆盖设备版本）"),
                    enabled: !isResolving,
                    action: onKeepMine
                )
                secondaryButton(String(localized: "用设备版本")) {
                    onUseDevice()
                }
                secondaryButton(String(localized: "另存副本")) {
                    onSaveCopy()
                }
            } else {
                WikiPrimaryButton(
                    title: String(localized: "另存副本"),
                    enabled: !isResolving,
                    action: onSaveCopy
                )
                secondaryButton(
                    String(localized: "放弃"),
                    destructive: true
                ) {
                    onCancel()
                }
            }
        }
        .disabled(isResolving)
        .padding(.horizontal, WikiStyle.inset)
        .padding(.top, 10)
        .padding(.bottom, 8)
        .background(WikiStyle.background(scheme))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(WikiStyle.hairline(scheme))
                .frame(height: 1 / UIScreen.main.scale)
        }
    }

    private func secondaryButton(
        _ title: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(WikiStyle.font(15.5, weight: .medium))
                .foregroundStyle(destructive ? WikiStyle.rose(scheme) : WikiStyle.ink(scheme))
                .frame(maxWidth: .infinity, minHeight: 52)
                .contentShape(.capsule)
                .background {
                    Capsule().fill(WikiStyle.card(scheme))
                }
                .overlay {
                    Capsule().strokeBorder(
                        WikiStyle.cardBorder(scheme),
                        lineWidth: 1 / UIScreen.main.scale
                    )
                }
        }
        .buttonStyle(WikiPressStyle())
        .opacity(isResolving ? 0.45 : 1)
    }
}
