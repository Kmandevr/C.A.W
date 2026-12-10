// Settings › About and help (the version, What's new, licences; Send feedback, Report a problem, a report copied to paste
// into an issue, and Engine diagnostics) and Settings › Privacy and updates (Updates, update_settings.dart, and the
// Privacy row: telemetry, what's sent, My data, the Policy and Terms). Each lives here once (#244; regrouped 2026-12-10).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../model/easter_eggs.dart';
import '../../model/problem_log.dart';
import '../../model/telemetry/telemetry.dart';
import '../../model/updates/update_service.dart';
import '../../platform/distribution.dart';
import '../../version.dart';
import '../privacy/feedback_sheet.dart';
import '../startup_screen.dart' show openAlphaNotice;
import '../crow.dart';
import '../haptics.dart';
import '../kit/controls.dart';
import '../theme.dart';
import '../tokens.dart';
import '../whats_new.dart';
import 'engine_diagnostics.dart';
import 'privacy_settings.dart';
import 'settings_deps.dart';
import 'settings_registry.dart';
import 'settings_widgets.dart';
import 'update_settings.dart';

/// Settings › Privacy and updates: Updates (the Play build has none: the store updates it) and Privacy.
class PrivacyUpdatesSettings extends StatelessWidget {
  const PrivacyUpdatesSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // Updates (owner, 2026-11-12); where Settings opens without the app, an inert service that checks nothing.
        if (selfUpdates) UpdateSettings(service: UpdateService.running ?? UpdateService.inert, state: deps.state),
        SettingsCardView(card: SettingsCard.privacy, rows: [
        // Telemetry and feedback exist once the app has started them (not in Settings opened alone).
        settingAction('about.privacy',
            icon: Icons.privacy_tip_outlined, iconColor: Neon.green,
            subtitle: privacySummary(Telemetry.current),
            onTap: () => showPrivacyPage(context, deps)),
        ]),
      ]);
}

/// Settings › About and help: C.A.W (the version, What's new, licences) and Help and feedback (Send feedback, its
/// place in Settings since 2026-12-10; Report a problem; Engine diagnostics).
class AboutSettings extends StatelessWidget {
  const AboutSettings({super.key, required this.deps});
  final SettingsDeps deps;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        SettingsCardView(card: SettingsCard.about, rows: [
        const AboutCrowRow(),
        // The changelog, bundled (the sheet after an update shows this version's entry).
        settingAction('about.whatsNew',
            icon: Icons.new_releases_outlined, iconColor: Neon.violet, onTap: () => showWhatsNewPage(context)),
        settingAction('about.licences',
            icon: Icons.description_outlined, iconColor: Neon.dim,
            subtitle: 'Including JetBrains Mono (SIL Open Font License 1.1). Every feather accounted for.',
            onTap: () => showLicensePage(context: context, applicationName: 'C.A.W')),
        ]),
        SettingsCardView(card: SettingsCard.help, rows: [
        settingAction('about.feedback',
            icon: Icons.rate_review_outlined, iconColor: Neon.blue,
            onTap: switch (Telemetry.current) {
              final t? => () => showFeedbackSheet(context, t),
              null => null,
            }),
        SettingRow(
          id: 'about.report',
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.s),
            child: KitRow(
            key: const ValueKey('report-problem'),
            icon: Icons.bug_report_outlined,
            iconColor: Neon.pink,
            title: 'Report a problem',
            subtitle: 'Copies a report (version, device, recent errors) to paste at $issuesUrl',
            onTap: () async {
              await Clipboard.setData(ClipboardData(text: ProblemLog.report()));
              if (!context.mounted) return;
              ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                content: Text('Report copied. Paste it into a new issue at $issuesUrl'),
                duration: const Duration(seconds: 6),
              ));
            },
          ),
          ),
        ),
        // Without the app (Settings opened alone: goldens, tests) the row shows but opens nothing.
        settingAction('about.diagnostics',
            icon: Icons.account_tree_outlined, iconColor: Neon.blue,
            subtitle: 'CPU, peaks, overloads, the master scope and spectrum, and each track\'s signal path',
            onTap: switch (deps.state) {
              final state? => () => showEngineDiagnostics(context, state),
              null => null,
            }),
        ]),
      ]);
}

/// About's first row: the crow (hold it and it caws), C.A.W and the version (it counts taps), the open-alpha notice
/// and a light line.
class AboutCrowRow extends StatelessWidget {
  const AboutCrowRow({super.key, this.eggs});
  final EasterEggs? eggs;

  @override
  Widget build(BuildContext context) {
    final e = eggs ?? EasterEggs.instance;
    return SettingRow(
      id: 'about.beta',
      child: ListTile(
        key: const ValueKey('action-about.beta'),
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
        leading: GestureDetector(
          key: const ValueKey('about-crow'),
          onLongPress: () {
            Haptics.tap();
            e.caw();
          },
          child: SizedBox.square(
              dimension: 32, child: CustomPaint(painter: CrowPainter(color: Neon.text, eye: Neon.pink))),
        ),
        title: const Text('Version'),
        subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          GestureDetector(
            key: const ValueKey('about-version'),
            behavior: HitTestBehavior.opaque,
            onTap: e.versionTapped,
            child: Text('C.A.W v$appVersion · $openAlphaNotice Projects are saved as you go.',
                style: const TextStyle(color: Neon.dim, fontSize: 12)),
          ),
          const Text('Built by a small flock, one note at a time.', style: TextStyle(color: Neon.dim, fontSize: 11)),
        ]),
      ),
    );
  }
}
