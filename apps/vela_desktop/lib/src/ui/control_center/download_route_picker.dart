// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:vela_core/vela_core.dart';

import '../appearance_tokens_ext.dart';
import 'control_center_widgets.dart';

/// Both installers receive the same redacted route snapshot. The last
/// candidate is the official endpoint. No URL enters the menu.
class DownloadRoutePicker extends StatelessWidget {
  const DownloadRoutePicker({super.key, required this.notice});

  final DownloadRouteNotice notice;

  String _label(int i) => i == notice.count - 1 ? '官方直连' : '镜像 ${i + 1}';

  @override
  Widget build(BuildContext context) {
    final reason = switch (notice.reason) {
      DownloadRouteReason.connecting => '正在连接',
      DownloadRouteReason.sampling => '正在测速',
      DownloadRouteReason.initial => '已选线路',
      DownloadRouteReason.slow => '持续低速，已换线',
      DownloadRouteReason.manual => '手动选择',
      DownloadRouteReason.fallback => '线路异常，已换线',
      DownloadRouteReason.restart => '重新下载',
      DownloadRouteReason.resume => '断点续传',
    };
    final select = notice.select;
    final style = controlCenterTextTheme(context).bodySmall!
        .copyWith(color: VelaAppearanceScope.of(context).textSecondaryColor);
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (notice.index >= 0)
          if (notice.count > 1 && select != null)
            SizedBox(
              // An open menu belongs to this attempt, even when the next
              // component uses the same indices.
              key: ObjectKey(notice),
              width: 144,
              child: ControlCenterDropdown<int>(
                key: const ValueKey('download-route-picker'),
                label: '选择下载线路',
                value: notice.index,
                items: [
                  for (var i = 0; i < notice.count; i++)
                    ControlCenterOption(
                      i,
                      _label(i),
                      enabled: i != notice.index,
                    ),
                ],
                onChanged: (index) => select(index),
              ),
            )
          else
            Text(_label(notice.index), style: style),
        Text(reason, style: style),
      ],
    );
  }
}
