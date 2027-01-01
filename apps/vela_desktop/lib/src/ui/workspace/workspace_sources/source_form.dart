// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../../appearance_tokens_ext.dart';
import '../../control_center/control_center_widgets.dart';
import '../workspace_models.dart' show MediaSourceProtocolWorkspaceX;
import 'source_status.dart';

Widget buildFormPane(
  VelaVisualTokens tokens, {
  required bool isEdit,
  required MediaSourceProtocol formProtocol,
  required String? formError,
  required TextEditingController nameController,
  required TextEditingController locationController,
  required TextEditingController usernameController,
  required TextEditingController secretController,
  required ValueChanged<MediaSourceProtocol> onProtocolChanged,
  required VoidCallback closeForm,
  required VoidCallback submitForm,
  required VoidCallback? pickFolder,
}) {
  final isNetwork = formProtocol.isNetwork;
  // Validation rebuilds this form. A successful submission removes it.
  var submitted = false;

  return Container(
    key: const ValueKey<String>('workspace-sources-form-pane'),
    decoration: BoxDecoration(
      color: tokens.surfaceColor,
      borderRadius: VelaVisualTokensFlutterX.cardRadius,
      border: Border.all(color: tokens.hairlineBorderColor),
    ),
    child: SingleChildScrollView(
      padding: const EdgeInsets.all(22),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Text(
                isEdit ? '编辑片源' : '添加片源',
                style: TextStyle(
                  color: tokens.textPrimaryColor,
                  fontSize: VelaTypographyTokens.display,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: '关闭',
                icon: Icon(Icons.close_rounded, color: tokens.textSecondaryColor),
                onPressed: closeForm,
              ),
            ],
          ),
          const SizedBox(height: 14),
          Text(
            '协议类型',
            style: TextStyle(
              color: tokens.textSecondaryColor,
              fontSize: VelaTypographyTokens.label,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final protocol in MediaSourceProtocol.values)
                tokens.choiceChip(
                  key: ValueKey<String>(
                    'workspace-source-protocol-${protocol.name}',
                  ),
                  label: protocol.displayLabel,
                  selected: formProtocol == protocol,
                  animationStyle: controlCenterChipAnimation(tokens),
                  onSelected: isEdit
                      ? null
                      : (_) {
                          if (!protocol.isNetwork && isNetwork) {
                            usernameController.clear();
                            secretController.clear();
                          }
                          onProtocolChanged(protocol);
                        },
                ),
            ],
          ),
          const SizedBox(height: 14),
          _buildTextField(
            tokens: tokens,
            fieldKey: const ValueKey<String>('workspace-source-name-field'),
            controller: nameController,
            label: '片源名称',
            hintText: formProtocol == MediaSourceProtocol.localDirectory
                ? '例如：本地动漫收藏'
                : '例如：家庭媒体库',
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: <Widget>[
              Expanded(
                child: _buildTextField(
                  tokens: tokens,
                  fieldKey: const ValueKey<String>(
                    'workspace-source-location-field',
                  ),
                  controller: locationController,
                  label: isNetwork ? '服务器地址' : '本地目录路径',
                  hintText: isNetwork
                      ? 'https://nas.example.com:8096'
                      : '选择本地番剧根目录',
                ),
              ),
              if (!isNetwork && pickFolder != null) ...<Widget>[
                const SizedBox(width: 10),
                SizedBox(
                  height: 44,
                  child: OutlinedButton.icon(
                    style: secondaryOutlinedStyle(tokens),
                    onPressed: pickFolder,
                    icon: const Icon(Icons.folder_open_rounded, size: 16),
                    label: const Text('浏览'),
                  ),
                ),
              ],
            ],
          ),
          if (isNetwork) ...<Widget>[
            const SizedBox(height: 12),
            _buildTextField(
              tokens: tokens,
              fieldKey: const ValueKey<String>(
                'workspace-source-username-field',
              ),
              controller: usernameController,
              obscureText: true,
              label: '用户名（可选）',
              hintText: isEdit ? '同一服务器可留空保留原凭据' : '输入访问账号',
            ),
            const SizedBox(height: 12),
            _buildTextField(
              tokens: tokens,
              fieldKey: const ValueKey<String>(
                'workspace-source-secret-field',
              ),
              controller: secretController,
              label: formProtocol == MediaSourceProtocol.webdav
                  ? '密码 / 应用密钥'
                  : '密码 / API 令牌',
              hintText: isEdit
                  ? '更换服务器、协议或端口需重新输入'
                  : '输入密码或令牌（仅安全存储，不明文回显）',
              obscureText: true,
            ),
          ],
          if (formError != null) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              formError,
              style: TextStyle(
                color: tokens.statusFg(kControlCenterDanger),
                fontSize: VelaTypographyTokens.label,
              ),
            ),
          ],
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: <Widget>[
              TextButton(
                style: tokens.workspaceActionStyle,
                onPressed: closeForm,
                child: const Text('取消'),
              ),
              const SizedBox(width: 10),
              // Secondary outlined style preserves the single solid accent CTA rule.
              OutlinedButton(
                key: const ValueKey<String>('workspace-sources-save-button'),
                style: OutlinedButton.styleFrom(
                  foregroundColor: tokens.accentTextColor,
                  side: BorderSide(color: tokens.accentColor),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 11,
                  ),
                  shape: const RoundedRectangleBorder(
                    borderRadius: VelaVisualTokensFlutterX.controlRadius,
                  ),
                ),
                onPressed: () {
                  if (submitted) return;
                  submitted = true;
                  submitForm();
                },
                child: const Text('保存片源'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

Widget _buildTextField({
  required VelaVisualTokens tokens,
  required Key fieldKey,
  required TextEditingController controller,
  required String label,
  required String hintText,
  bool obscureText = false,
}) {
  return Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(
        label,
        style: TextStyle(
          color: tokens.textSecondaryColor,
          fontSize: VelaTypographyTokens.label,
          fontWeight: FontWeight.w600,
        ),
      ),
      const SizedBox(height: 6),
      TextField(
        key: fieldKey,
        controller: controller,
        obscureText: obscureText,
        enableSuggestions: !obscureText,
        autocorrect: !obscureText,
        cursorColor: tokens.accentColor,
        style: TextStyle(
          color: tokens.textPrimaryColor,
          fontSize: VelaTypographyTokens.body,
        ),
        decoration: InputDecoration(
          hintText: hintText,
          hintStyle: TextStyle(
            color: tokens.textMutedColor,
            fontSize: VelaTypographyTokens.label,
          ),
          filled: true,
          fillColor: tokens.insetSurfaceColor,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 11,
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            borderSide: BorderSide(color: tokens.hairlineBorderColor),
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: VelaVisualTokensFlutterX.controlRadius,
            borderSide: BorderSide(color: tokens.focusRingColor, width: 2),
          ),
        ),
      ),
    ],
  );
}
