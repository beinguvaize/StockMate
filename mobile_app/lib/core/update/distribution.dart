/// Which store a build is made for.
///
/// One switch, set at build time:
///
///   flutter build apk --release                                   → github
///   flutter build appbundle --release --dart-define=DISTRIBUTION=play → play
///
/// The GitHub APK is the default and is unchanged: it checks GitHub Releases
/// and installs the new APK itself. A Google Play build must not do that —
/// Play's Device and Network Abuse policy says an app "may not modify,
/// replace, or update itself using any method other than Google Play's update
/// mechanism" — so in the Play build the self-updater never runs and its
/// Settings button is hidden. Play itself delivers the updates.
///
/// The same `--dart-define` is read by android/app/build.gradle.kts, which
/// strips the install permissions (REQUEST_INSTALL_PACKAGES and friends, added
/// by the ota_update plugin) from the Play build's manifest. Keep the name in
/// step with that file.
library;

enum Distribution { github, play }

/// The raw value of `--dart-define=DISTRIBUTION=...`; empty when not given.
const String kDistributionDefine = String.fromEnvironment('DISTRIBUTION');

/// Anything other than `play` is the GitHub build, so a typo can never turn
/// the updater off on the phones that depend on it.
Distribution parseDistribution(String raw) =>
    raw.trim().toLowerCase() == 'play' ? Distribution.play : Distribution.github;

/// This build's channel.
final Distribution kDistribution = parseDistribution(kDistributionDefine);

/// True only for the GitHub APK: the one build allowed to update itself.
bool selfUpdateAllowedFor(Distribution d) => d == Distribution.github;

/// Set by tests to try the other build. The app never sets it.
Distribution? debugDistribution;

/// True in the Google Play build. It may not lead anyone to pay outside Play,
/// and it records no location.
bool get isPlayBuild => (debugDistribution ?? kDistribution) == Distribution.play;

/// A server's plan refusal ends by asking for an upgrade: that sentence is
/// left out in the Play build. The rest, codes included, stays.
String withoutUpgradeAsk(String s) => isPlayBuild && s.contains('PLAN_')
    ? s.replaceAll(RegExp(r'\s*\bUpgrade\b[^.]*\.'), '')
    : s;
