import 'package:flutter/material.dart';
import '../i18n/solunar_i18n.dart';
import '../services/solunar_ssh_service.dart';
import '../theme/solunar_theme.dart';

/// Prompts the user to verify an SSH host key on first connection (TOFU)
/// or warns loudly when a previously recorded host fingerprint has changed.
Future<bool> showSshHostKeyDialog(
  BuildContext context,
  SshHostKeyPrompt prompt,
) async {
  if (!context.mounted) return false;
  final c = context.solunar;
  final result = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => AlertDialog(
      backgroundColor: c.bgSurfaceElevated,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: prompt.isChanged ? c.statusDanger : c.borderDefault,
        ),
      ),
      title: Row(
        children: [
          Icon(
            prompt.isChanged
                ? Icons.gpp_bad_rounded
                : Icons.verified_user_outlined,
            size: 20,
            color: prompt.isChanged ? c.statusDanger : c.accentPrimary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              prompt.isChanged
                  ? st('警告：远程主机指纹已变更')
                  : st('验证远程主机指纹'),
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: prompt.isChanged ? c.statusDanger : c.textPrimary,
              ),
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 440,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              prompt.isChanged
                  ? st(
                      '主机 {host} 的 SSH 密钥指纹与本地记录不一致。这可能是服务器重装导致，也可能是中间人攻击，请确认后再继续。',
                      {'host': prompt.hostKey},
                    )
                  : st(
                      '首次连接主机 {host}，请核对以下 SSH 主机密钥指纹：',
                      {'host': prompt.hostKey},
                    ),
              style: TextStyle(
                fontSize: 12.5,
                height: 1.5,
                color: c.textSecondary,
              ),
            ),
            const SizedBox(height: 12),
            if (prompt.isChanged && prompt.previousFingerprint != null) ...[
              Text(
                st('上次记录的指纹'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.textTertiary,
                ),
              ),
              const SizedBox(height: 4),
              _FingerprintBox(
                text: prompt.previousFingerprint!,
                c: c,
              ),
              const SizedBox(height: 10),
              Text(
                st('当前服务器指纹'),
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: c.statusDanger,
                ),
              ),
              const SizedBox(height: 4),
            ],
            _FingerprintBox(
              text: '${prompt.keyType} ${prompt.fingerprint}',
              c: c,
              highlightDanger: prompt.isChanged,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: Text(
            prompt.isChanged ? st('取消连接') : st('取消'),
            style: TextStyle(color: c.textSecondary),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(
            prompt.isChanged ? st('更新指纹并继续') : st('信任并连接'),
            style: TextStyle(
              fontWeight: FontWeight.w600,
              color: prompt.isChanged ? c.statusDanger : c.accentPrimary,
            ),
          ),
        ),
      ],
    ),
  );
  return result == true;
}

class _FingerprintBox extends StatelessWidget {
  const _FingerprintBox({
    required this.text,
    required this.c,
    this.highlightDanger = false,
  });

  final String text;
  final SolunarColors c;
  final bool highlightDanger;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: highlightDanger ? c.statusDangerSoft : c.bgInput,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(
          color: highlightDanger
              ? c.statusDanger.withValues(alpha: 0.45)
              : c.borderSubtle,
        ),
      ),
      child: SelectableText(
        text,
        style: TextStyle(
          fontFamily: SolunarTheme.monoFont,
          fontFamilyFallback: SolunarTheme.monoFontFallback,
          fontSize: 11.5,
          color: highlightDanger ? c.statusDanger : c.textPrimary,
        ),
      ),
    );
  }
}
