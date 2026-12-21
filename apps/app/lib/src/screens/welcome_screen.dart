import 'package:material_ui/material_ui.dart';

import '../context.dart';
import '../widgets/sonar_page.dart';
import 'add_vault.dart';

/// Shown until the first vault is added.
class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final palette = context.palette;
    return SonarPage(
      sonarSize: 220,
      children: [
        Text(
          // One sentence per line. The website and the video share this
          // string, so the break is not in the ARB.
          l10n.welcomeTagline.replaceFirst(RegExp(r'(?<=[.。])\s*(?=\S)'), '\n'),
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 16, color: palette.muted),
        ),
        const SizedBox(height: 40),
        FilledButton.icon(
          onPressed: () => addVaultWith(context, AddVaultChoice.create),
          icon: const Icon(Icons.add_rounded),
          label: Text(l10n.createVault),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: () => addVaultWith(context, AddVaultChoice.open),
          icon: const Icon(Icons.key_rounded),
          label: Text(l10n.openVault),
        ),
        const SizedBox(height: 24),
        Center(
          child: TextButton.icon(
            onPressed: () => _showNostr(context),
            style: TextButton.styleFrom(foregroundColor: palette.muted),
            icon: const Icon(Icons.info_outline_rounded),
            label: Text(l10n.builtOnNostr),
          ),
        ),
      ],
    );
  }
}

Future<void> _showNostr(BuildContext context) {
  final l10n = context.l10n;
  return showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(l10n.builtOnNostr),
      content: Text(l10n.builtOnNostrBody),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.close),
        ),
      ],
    ),
  );
}
