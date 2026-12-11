import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../state/app_state.dart';
import '../theme/solunar_theme.dart';
import '../widgets/common_widgets.dart';

class FilesView extends StatelessWidget {
  const FilesView({super.key, required this.state});
  final SolunarAppState state;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final s = state;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(st('文件传输 · Win11 渲染节点 01'),
                          style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w700,
                              color: c.textPrimary)),
                      const SizedBox(width: 10),
                      const PillTag(label: 'P2P 直连 · 42.8 MB/s', online: true),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(st('选中文件后点击中间传输箭头，支持断点续传与目录批量同步'),
                      style: TextStyle(fontSize: 12, color: c.textTertiary)),
                ],
              ),
              Row(
                children: [
                  SolunarButton(
                    label: '远程终端',
                    small: true,
                    onPressed: () => s.setView(AppView.terminal),
                  ),
                  const SizedBox(width: 8),
                  SolunarButton(
                    label: '切回远程桌面',
                    small: true,
                    variant: SolunarButtonVariant.primary,
                    onPressed: () => s.setView(AppView.remote),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 14),

          // Dual Panes
          Expanded(
            child: Row(
              children: [
                Expanded(
                  child: _FilePane(
                    title: '本机 · macOS',
                    path: '/Users/kyleotsai/Documents/VS_Projects',
                    files: s.localFiles,
                    onToggleSelect: (f) {
                      f.selected = !f.selected;
                      s.showToast(f.selected
                          ? st('已选中 {name}', {'name': f.name})
                          : st('已取消选中'));
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SolunarIconButton(
                        icon: Icons.arrow_forward_rounded,
                        size: 36,
                        iconSize: 18,
                        tooltip: '上传选中项到远程',
                        onPressed: () => s.enqueueSelectedFiles(toRemote: true),
                      ),
                      const SizedBox(height: 8),
                      SolunarIconButton(
                        icon: Icons.arrow_back_rounded,
                        size: 36,
                        iconSize: 18,
                        tooltip: '下载选中项到本机',
                        onPressed: () => s.enqueueSelectedFiles(toRemote: false),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: _FilePane(
                    title: '远程 · Win11 渲染节点',
                    accentTitle: true,
                    path: r'D:\RenderAssets\Solunar_Promo_4K',
                    files: s.remoteFiles,
                    onToggleSelect: (f) {
                      f.selected = !f.selected;
                      s.showToast(f.selected
                          ? st('已选中 {name}', {'name': f.name})
                          : st('已取消选中'));
                    },
                  ),
                ),
              ],
            ),
          ),

          const SizedBox(height: 12),

          // Transfer Queue
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: c.bgSurface,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: c.borderSubtle),
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      s.transferQueue.isEmpty
                          ? st('传输队列（当前空闲）')
                          : st('传输队列（{count} 项进行中）',
                              {'count': '${s.transferQueue.length}'}),
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary),
                    ),
                    Text('42.8 MB/s',
                        style: TextStyle(
                            fontFamily: SolunarTheme.monoFont,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: c.statusOnline)),
                  ],
                ),
                if (s.transferQueue.isNotEmpty) const SizedBox(height: 10),
                for (final task in s.transferQueue.take(3))
                  Padding(
                    padding: const EdgeInsets.only(bottom: 6),
                    child: Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: Text(
                            '${task.name}  ${task.direction}',
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: c.textPrimary),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          flex: 3,
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(99),
                            child: LinearProgressIndicator(
                              value: task.progress,
                              minHeight: 5,
                              backgroundColor: c.bgInput,
                              valueColor: AlwaysStoppedAnimation(c.accentPrimary),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        SizedBox(
                          width: 108,
                          child: Text(
                            task.sizeLabel,
                            textAlign: TextAlign.right,
                            style: TextStyle(
                              fontFamily: SolunarTheme.monoFont,
                              fontSize: 11.5,
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        SolunarButton(
                          label: task.paused ? '继续' : '暂停',
                          small: true,
                          onPressed: () {
                            task.paused = !task.paused;
                            s.showToast(task.paused ? st('已暂停传输') : st('已恢复传输'));
                          },
                        ),
                        const SizedBox(width: 4),
                        SolunarButton(
                          label: '取消',
                          small: true,
                          variant: SolunarButtonVariant.ghost,
                          onPressed: () {
                            s.transferQueue.remove(task);
                            s.showToast(st('已取消传输任务'));
                          },
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _FilePane extends StatelessWidget {
  const _FilePane({
    required this.title,
    required this.path,
    required this.files,
    required this.onToggleSelect,
    this.accentTitle = false,
  });

  final String title;
  final String path;
  final List<FileEntry> files;
  final ValueChanged<FileEntry> onToggleSelect;
  final bool accentTitle;

  @override
  Widget build(BuildContext context) {
    final c = context.solunar;
    final selectedCnt = files.where((f) => f.selected).length;

    return Container(
      decoration: BoxDecoration(
        color: c.bgSurface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: c.borderSubtle),
      ),
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text(
                  st(title),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: accentTitle ? c.accentPrimary : c.textPrimary,
                  ),
                ),
                Text(st('新建文件夹'),
                    style: TextStyle(fontSize: 11.5, color: c.textSecondary)),
              ],
            ),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
            decoration: BoxDecoration(
              color: c.bgInput,
              border: Border.symmetric(
                  horizontal: BorderSide(color: c.borderSubtle)),
            ),
            child: Row(
              children: [
                Icon(Icons.folder_open_rounded,
                    size: 14, color: c.textTertiary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    path,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: SolunarTheme.monoFont,
                      fontSize: 11.5,
                      color: c.textSecondary,
                    ),
                  ),
                ),
              ],
            ),
          ),
          // Column header
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
            child: Row(
              children: [
                Expanded(
                    child: Text(st('名称'),
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary))),
                SizedBox(
                    width: 68,
                    child: Text(st('大小'),
                        textAlign: TextAlign.right,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary))),
                SizedBox(
                    width: 78,
                    child: Text(st('修改时间'),
                        textAlign: TextAlign.right,
                        style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: c.textTertiary))),
              ],
            ),
          ),
          Divider(color: c.borderSubtle, height: 1),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.all(6),
              itemCount: files.length,
              itemBuilder: (_, idx) {
                final f = files[idx];
                return MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => onToggleSelect(f),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 7),
                      decoration: BoxDecoration(
                        color: f.selected
                            ? c.accentPrimarySoft
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            f.isFolder
                                ? Icons.folder_rounded
                                : Icons.insert_drive_file_outlined,
                            size: 15,
                            color: f.isFolder ? c.accentSolar : c.textTertiary,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              f.name,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  fontSize: 12.5, color: c.textPrimary),
                            ),
                          ),
                          SizedBox(
                            width: 68,
                            child: Text(
                              f.size,
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                  fontFamily: SolunarTheme.monoFont,
                                  fontSize: 11.5,
                                  color: c.textTertiary),
                            ),
                          ),
                          SizedBox(
                            width: 78,
                            child: Text(
                              f.date,
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                  fontSize: 11.5, color: c.textTertiary),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: c.bgInput,
              border: Border(top: BorderSide(color: c.borderSubtle)),
              borderRadius:
                  const BorderRadius.vertical(bottom: Radius.circular(11)),
            ),
            child: Text(
              st('已选 {sel} 项 · 共 {total} 项',
                  {'sel': '$selectedCnt', 'total': '${files.length}'}),
              style: TextStyle(fontSize: 11, color: c.textTertiary),
            ),
          ),
        ],
      ),
    );
  }
}
