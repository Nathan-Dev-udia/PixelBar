import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ondadeck/core/memory/lifecycle_memory_manager.dart';
import 'package:ondadeck/core/rendering/shader_background.dart';
import 'package:ondadeck/core/state/library_controller.dart';
import 'package:ondadeck/data/metadata/game_metadata_service.dart';
import 'package:ondadeck/data/theme/theme_package_service.dart';
import 'package:ondadeck/data/theme/zip_archive_extractor.dart';
import 'package:ondadeck/data/update/app_update_service.dart';
import 'package:ondadeck/domain/models/emulator_profile.dart';
import 'package:ondadeck/domain/models/game_item.dart';
import 'package:ondadeck/domain/models/launch_config.dart';
import 'package:ondadeck/domain/models/launcher_settings.dart';
import 'package:ondadeck/domain/models/library_state.dart';
import 'package:ondadeck/domain/models/platform_models.dart';
import 'package:ondadeck/domain/models/theme_manifest.dart';
import 'package:ondadeck/domain/repositories/game_library_repository.dart';
import 'package:ondadeck/domain/repositories/launcher_gateway.dart';
import 'package:ondadeck/main.dart';
import 'package:ondadeck/themes/data_driven/data_driven_theme_engine.dart';
import 'package:ondadeck/themes/manager/theme_manager_screen.dart';
import 'package:ondadeck/themes/update/app_update_dialog.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;

class _FakeHibernationParticipant implements HibernationParticipant {
  final List<HibernationLevel> hibernations = [];
  int wakeCount = 0;

  @override
  void onHibernate(HibernationLevel level) => hibernations.add(level);

  @override
  void onWake() => wakeCount++;
}

class _FakeLauncherGateway implements LauncherGateway {
  _FakeLauncherGateway({
    this.installedApps = const [],
    this.pickedFile,
    this.pickedDirectory,
    this.directoryEntries = const [],
  });

  final List<InstalledApp> installedApps;
  final SafEntry? pickedFile;
  final SafEntry? pickedDirectory;
  final List<SafEntry> directoryEntries;
  final List<LaunchConfig> launchedConfigs = [];
  final List<String> installedApkPaths = [];
  final List<String> openedAppSettingsPackages = [];
  bool installApkReturnValue = true;

  @override
  Future<List<InstalledApp>> getInstalledApps({bool gamesOnly = false}) async =>
      gamesOnly ? installedApps.where((a) => a.isGame).toList() : installedApps;

  @override
  Future<Map<String, String>> getAppIcons(
    List<String> packageNames, {
    required int sizePx,
  }) async => const {};

  @override
  Future<bool> isPackageInstalled(String packageName) async =>
      installedApps.any((a) => a.packageName == packageName);

  @override
  Future<void> launch(LaunchConfig config) async {
    launchedConfigs.add(config);
  }

  @override
  Future<SafEntry?> pickDirectory({String? initialUri}) async =>
      pickedDirectory;

  @override
  Future<SafEntry?> pickFile({List<String> mimeTypes = const ['*/*']}) async =>
      pickedFile;

  @override
  Future<String> copyDocumentToCache(
    String uri, {
    String? preferredName,
  }) async => uri;

  @override
  Future<List<PersistedUri>> getPersistedUris() async => const [];

  @override
  Future<void> releasePersistedUri(String uri) async {}

  @override
  Future<List<SafEntry>> listDirectory(
    String treeUri, {
    bool recursive = false,
    Set<String>? extensions,
    int maxDepth = 6,
    int limit = 20000,
  }) async {
    if (extensions == null) return directoryEntries;
    return [
      for (final entry in directoryEntries)
        if (!entry.isDirectory && extensions.contains(entry.extension)) entry,
    ];
  }

  @override
  Future<String> importArtwork(
    String uri, {
    required int maxWidth,
    required int maxHeight,
  }) async => '';

  @override
  Future<String> readText(String uri) async => '';

  @override
  Future<bool> installApk(String filePath) async {
    installedApkPaths.add(filePath);
    return installApkReturnValue;
  }

  @override
  Future<bool> openAppSettings(String packageName) async {
    openedAppSettingsPackages.add(packageName);
    return true;
  }

  @override
  Future<DeviceProfile> getDeviceProfile() async => const DeviceProfile(
    sdkInt: 34,
    totalRamBytes: 8 * 1024 * 1024 * 1024,
    isLowRamDevice: false,
    memoryClassMb: 512,
    manufacturer: 'OndaTest',
    model: 'DeckSim',
  );
}

class _InMemoryGameLibraryRepository implements GameLibraryRepository {
  _InMemoryGameLibraryRepository({
    LauncherSettings initialSettings = const LauncherSettings(
      reduceMotion: true,
      autoImportGames: true,
    ),
  }) : _settings = initialSettings;

  final Map<String, GameItem> _games = {};
  LauncherSettings _settings;

  @override
  Future<List<GameItem>> loadAll() async => _games.values.toList();

  @override
  Future<void> upsertAll(List<GameItem> games) async {
    for (final g in games) {
      _games[g.id] = g;
    }
  }

  @override
  Future<void> removeByIds(List<String> ids) async {
    for (final id in ids) {
      _games.remove(id);
    }
  }

  @override
  Future<void> recordLaunch(String id, DateTime at) async {
    final existing = _games[id];
    if (existing != null) {
      _games[id] = existing.copyWith(
        playCount: existing.playCount + 1,
        lastPlayedAt: at,
      );
    }
  }

  @override
  Future<void> setFavorite(String id, {required bool favorite}) async {
    final existing = _games[id];
    if (existing != null) {
      _games[id] = existing.copyWith(favorite: favorite);
    }
  }

  @override
  Future<void> setHidden(String id, {required bool hidden}) async {
    final existing = _games[id];
    if (existing != null) {
      _games[id] = existing.copyWith(hidden: hidden);
    }
  }

  @override
  Future<LauncherSettings> loadSettings() async => _settings;

  @override
  Future<void> saveSettings(LauncherSettings settings) async {
    _settings = settings;
  }
}

void main() {
  tearDown(() {
    LifecycleMemoryManager.instance.debugReset();
    LifecycleMemoryManager.instance.uninstall();
  });

  group('LaunchConfig & EmulatorPresets', () {
    test('substitutes ROM URI tokens and validates cleanly', () {
      expect(EmulatorPresets.dolphin.template.validationError, isNotNull);

      final item = EmulatorPresets.dolphin.createGame(
        romUri:
            'content://com.android.externalstorage.documents/tree/gc/melee.rvz',
        romName: 'Super Smash Bros Melee.rvz',
        platform: 'gc',
        now: DateTime(2026, 1, 1),
      );

      expect(item.title, 'Super Smash Bros Melee');
      expect(item.kind, GameKind.emulated);
      expect(item.platform, 'gc');
      expect(item.launch.validationError, isNull);
      expect(
        item.launch.extras['AutoStartFile'],
        const LaunchExtra.string(
          'content://com.android.externalstorage.documents/tree/gc/melee.rvz',
        ),
      );

      final decoded = LaunchConfig.fromJson(item.launch.toJson());
      expect(decoded, item.launch);
    });
  });

  group('ThemeManifest', () {
    test('parses wireframe_debug theme.json schema', () {
      final raw = File(
        'assets/themes/wireframe_debug/theme.json',
      ).readAsStringSync();
      final manifest = ThemeManifest.parse(
        raw,
        basePath: 'assets/themes/wireframe_debug',
      );

      expect(manifest.id, 'wireframe_debug');
      expect(manifest.engine, 'wireframe_debug');
      expect(manifest.color('accent', 0), 0xFF00E5FF);
      expect(manifest.option<int>('iconSize', 0), 72);
      expect(manifest.audio.enabled, isFalse);
    });
  });

  group('LifecycleMemoryManager', () {
    testWidgets(
      'enforces 60 MB ceiling, soft pause hibernation, and hard launch hibernation',
      (tester) async {
        final manager = LifecycleMemoryManager.instance..install();
        final participant = _FakeHibernationParticipant();
        manager.register(participant);

        expect(
          PaintingBinding.instance.imageCache.maximumSizeBytes,
          LifecycleMemoryManager.maxImageCacheBytes,
        );

        manager.applyDeviceBudget(isLowRamDevice: true, memoryClassMb: 128);
        expect(
          PaintingBinding.instance.imageCache.maximumSizeBytes,
          LifecycleMemoryManager.lowRamImageCacheBytes,
        );

        manager.didChangeAppLifecycleState(AppLifecycleState.paused);
        expect(manager.hibernation.value, HibernationLevel.soft);
        expect(participant.hibernations, [HibernationLevel.soft]);

        manager.didChangeAppLifecycleState(AppLifecycleState.resumed);
        expect(manager.hibernation.value, isNull);
        expect(participant.wakeCount, 1);

        final prep = manager.prepareForLaunch();
        await tester.pump();
        await prep;
        expect(manager.hibernation.value, HibernationLevel.hard);
        expect(participant.hibernations.last, HibernationLevel.hard);
      },
    );
  });

  group('WireframeDebugTheme gamepad navigation & launch', () {
    testWidgets(
      'lists installed games, navigates with D-Pad arrows, and launches with GameButtonA',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        LifecycleMemoryManager.instance.install();

        final fakeGateway = _FakeLauncherGateway(
          installedApps: const [
            InstalledApp(
              packageName: 'com.test.alpha',
              label: 'Alpha Game',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.test.beta',
              label: 'Beta Port',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.test.utility',
              label: 'Utility App',
              isGame: false,
            ),
          ],
        );
        final fakeRepo = _InMemoryGameLibraryRepository();
        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_widget_themes_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );
        const fakeCandidate = MetadataCandidate(
          provider: 'Steam',
          externalId: '1234',
          title: 'Alpha Game Remastered',
          description: 'Clássico de ação 16-bit com fases inéditas.',
          developer: 'Onda Studio',
          releaseYear: '2026',
        );
        final metadataService = GameMetadataService(
          searchOverride: (query, {steamGridDbApiKey}) async => const [
            fakeCandidate,
          ],
          detailsOverride: (candidate, {steamGridDbApiKey}) async =>
              fakeCandidate,
          mediaDirProvider: () async => tempThemesDir.path,
        );

        late ProviderContainer container;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(fakeGateway),
              gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
              themePackageServiceProvider.overrideWithValue(packageService),
              gameMetadataServiceProvider.overrideWithValue(metadataService),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        // Allow initialize() and Isolate.run calls to complete, pumping FakeAsync microtasks each tick.
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.categories.isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(find.text('Alpha Game'), findsNWidgets(2));
        expect(find.text('Beta Port'), findsOneWidget);
        expect(find.text('Utility App'), findsNothing);
        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.test.alpha',
        );

        // Navigate right via D-Pad.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();
        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.test.beta',
        );

        // Launch focused game via Gamepad A button.
        await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonA);
        await tester.pump();
        for (var i = 0; i < 20 && fakeGateway.launchedConfigs.isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
        }

        expect(fakeGateway.launchedConfigs, [
          const LaunchConfig.package('com.test.beta'),
        ]);
        expect(
          LifecycleMemoryManager.instance.hibernation.value,
          HibernationLevel.hard,
        );
      },
    );
  });

  group('ThemeLayoutNode & DataDrivenThemeEngine bindings', () {
    test('parses built-in wireframe_debug layout.json and manifest.json', () {
      final manifestRaw = File(
        'assets/themes/wireframe_debug/manifest.json',
      ).readAsStringSync();
      final layoutRaw = File(
        'assets/themes/wireframe_debug/layout.json',
      ).readAsStringSync();

      final manifest = ThemeManifest.parse(
        manifestRaw,
        basePath: 'assets/themes/wireframe_debug',
        isBuiltIn: true,
      ).copyWith(layout: ThemeLayoutNode.parse(layoutRaw));

      expect(manifest.id, 'wireframe_debug');
      expect(manifest.engine, 'data_driven');
      expect(manifest.isBuiltIn, isTrue);
      expect(manifest.layout, isNotNull);
      expect(manifest.layout!.type, ThemeNodeType.stack);
      expect(manifest.colors['accent'], 0xFF00E5FF);
    });

    test('evaluates {{selectedGame.*}} and {{theme.*}} tokens', () {
      final game = GameItem(
        id: 'pkg:com.test.zelda',
        title: 'Zelda Recomp',
        kind: GameKind.recompPort,
        source: GameSource.manual,
        platform: 'n64',
        launch: const LaunchConfig.package('com.test.zelda'),
        media: const MediaAssets(
          iconPath: '/tmp/icon.png',
          coverPath: '/tmp/cover.png',
          logoPath: '/tmp/logo.png',
          bannerPath: '/tmp/banner.png',
        ),
        playCount: 3,
        lastPlayedAt: DateTime(2026, 3, 10, 14, 30),
        addedAt: DateTime(2026, 1, 1),
      );
      final category = GameCategory(
        id: 'all',
        title: 'Todos',
        kind: CategoryKind.recomp,
        games: [game],
      );
      final state = LibraryState(
        status: LibraryStatus.ready,
        categories: [category],
        focusedGameId: game.id,
        settings: const LauncherSettings(),
        theme: const ThemeManifest(
          id: 'custom',
          name: 'Custom Theme',
          author: 'Onda Pixel',
          version: '1.0.0',
          engine: 'data_driven',
          basePath: '/tmp',
          defaultColors: {'accent': 0xFFFF5370},
          colors: {'accent': 0xFFFF5370},
        ),
      );

      expect(
        DataDrivenThemeEngine.resolveBindings(
          '{{selectedGame.title}} [{{selectedGame.platform}}] ({{selectedGame.playCount}}x) {{theme.accent}}',
          state: state,
          category: category,
          game: game,
        ),
        'Zelda Recomp [N64] (3x) #FF5370',
      );
      expect(
        DataDrivenThemeEngine.resolveBindings(
          '{{selectedGame.clearLogo}}|{{selectedGame.heroBanner}}|{{selectedGame.cover}}|{{library.totalGames}}',
          state: state,
          category: category,
          game: game,
        ),
        '/tmp/logo.png|/tmp/banner.png|/tmp/cover.png|1',
      );
    });
  });

  group('ZipArchiveExtractor & ThemePackageService', () {
    test(
      'imports valid .ondatheme archive, manages overrides & protects built-in',
      () async {
        final tempDir = Directory.systemTemp.createTempSync(
          'ondadeck_pkg_test_',
        );
        addTearDown(() {
          if (tempDir.existsSync()) {
            tempDir.deleteSync(recursive: true);
          }
        });

        final service = ThemePackageService(
          themesDirProvider: () async => p.join(tempDir.path, 'themes'),
        );

        final manifestJson = jsonEncode({
          'id': 'neon_arcade',
          'name': 'Neon Arcade',
          'author': 'Comunidade',
          'version': '1.0.0',
          'description': 'Tema de teste comunitário',
          'previewImage': 'assets/preview.png',
          'colors': {
            'primary': '#101420',
            'accent': '#00E5FF',
            'background': '#05070B',
            'textPrimary': '#FFFFFF',
            'textSecondary': '#9AA4B2',
            'focusGlow': '#00E5FF',
          },
        });
        final layoutJson = jsonEncode({
          'type': 'Stack',
          'children': [
            {
              'type': 'DynamicBackground',
              'image': 'assets/bg.png',
              'color': '{{theme.background}}',
            },
            {
              'type': 'MediaCarousel',
              'direction': 'horizontal',
              'itemAsset': 'cover',
            },
          ],
        });

        final validZipBytes = ZipArchiveExtractor.createZipBytes({
          'manifest.json': Uint8List.fromList(utf8.encode(manifestJson)),
          'layout.json': Uint8List.fromList(utf8.encode(layoutJson)),
          'assets/preview.png': Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]),
          'assets/bg.png': Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]),
        });
        final archivePath = p.join(tempDir.path, 'neon_arcade.ondatheme');
        File(archivePath).writeAsBytesSync(validZipBytes);

        final imported = await service.importThemePackage(archivePath);
        expect(imported.id, 'neon_arcade');
        expect(imported.isBuiltIn, isFalse);
        expect(imported.colors['accent'], 0xFF00E5FF);
        expect(imported.layout, isNotNull);

        final installed = await service.listInstalledThemes();
        expect(
          installed.map((t) => t.id),
          containsAll(['wireframe_debug', 'psp_xmb', 'neon_arcade']),
        );
        expect(installed.any((t) => t.id == 'ps3_xmb'), isFalse);

        final overridden = await service.saveColorOverrides('neon_arcade', {
          'accent': 0xFFFF5370,
        });
        expect(overridden.colors['accent'], 0xFFFF5370);
        expect(overridden.defaultColors['accent'], 0xFF00E5FF);

        final reset = await service.resetColorOverrides('neon_arcade');
        expect(reset.colors['accent'], 0xFF00E5FF);

        await expectLater(
          service.deleteImportedTheme('wireframe_debug'),
          throwsA(isA<ThemeManifestException>()),
        );
        await expectLater(
          service.deleteImportedTheme('psp_xmb'),
          throwsA(isA<ThemeManifestException>()),
        );

        await service.deleteImportedTheme('neon_arcade');
        final afterDelete = await service.listInstalledThemes();
        expect(afterDelete.any((t) => t.id == 'neon_arcade'), isFalse);
      },
    );

    test('rejects path traversal and missing referenced assets', () async {
      final tempDir = Directory.systemTemp.createTempSync('ondadeck_sec_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final service = ThemePackageService(
        themesDirProvider: () async => p.join(tempDir.path, 'themes'),
      );

      final traversalBytes = ZipArchiveExtractor.createZipBytes({
        '../evil.txt': Uint8List.fromList(utf8.encode('pwned')),
        'manifest.json': Uint8List.fromList(utf8.encode('{}')),
      });
      final traversalPath = p.join(tempDir.path, 'evil.zip');
      File(traversalPath).writeAsBytesSync(traversalBytes);

      await expectLater(
        service.importThemePackage(traversalPath),
        throwsA(isA<ThemeManifestException>()),
      );

      final missingAssetManifest = jsonEncode({
        'id': 'broken_theme',
        'name': 'Broken Theme',
        'author': 'Test',
        'version': '1.0.0',
        'previewImage': 'assets/does_not_exist.png',
        'colors': {'accent': '#00E5FF'},
      });
      final missingAssetLayout = jsonEncode({'type': 'Stack', 'children': []});
      final missingAssetZip = ZipArchiveExtractor.createZipBytes({
        'manifest.json': Uint8List.fromList(utf8.encode(missingAssetManifest)),
        'layout.json': Uint8List.fromList(utf8.encode(missingAssetLayout)),
      });
      final missingPath = p.join(tempDir.path, 'broken.ondatheme');
      File(missingPath).writeAsBytesSync(missingAssetZip);

      await expectLater(
        service.importThemePackage(missingPath),
        throwsA(isA<ThemeManifestException>()),
      );
    });
  });

  group('ThemeManagerDialog & SAF import integration', () {
    testWidgets('imports theme via SAF, activates it, and edits/resets colors', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 720);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      LifecycleMemoryManager.instance.install();

      final tempDir = Directory.systemTemp.createTempSync('ondadeck_mgr_test_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final manifestJson = jsonEncode({
        'id': 'retro_deck',
        'name': 'Retro Deck',
        'author': 'Onda Community',
        'version': '1.1.0',
        'description': 'Layout horizontal retrô',
        'colors': {
          'primary': '#1E1B2E',
          'accent': '#FFC400',
          'background': '#0D0B14',
          'surface': '#171426',
          'textPrimary': '#FFFFFF',
          'textSecondary': '#A6A1C0',
          'focusGlow': '#FFC400',
        },
      });
      final layoutJson = jsonEncode({
        'type': 'Stack',
        'children': [
          {'type': 'DynamicBackground', 'color': '{{theme.background}}'},
          {
            'type': 'MediaCarousel',
            'direction': 'horizontal',
            'itemAsset': 'cover',
          },
        ],
      });
      final zipBytes = ZipArchiveExtractor.createZipBytes({
        'manifest.json': Uint8List.fromList(utf8.encode(manifestJson)),
        'layout.json': Uint8List.fromList(utf8.encode(layoutJson)),
      });
      final archiveFile = File(p.join(tempDir.path, 'retro_deck.ondatheme'))
        ..writeAsBytesSync(zipBytes);

      final fakeGateway = _FakeLauncherGateway(
        installedApps: const [
          InstalledApp(
            packageName: 'com.test.sonic',
            label: 'Sonic Mania',
            isGame: true,
          ),
        ],
        pickedFile: SafEntry(
          uri: archiveFile.path,
          name: 'retro_deck.ondatheme',
          isDirectory: false,
          size: zipBytes.length,
        ),
      );
      final fakeRepo = _InMemoryGameLibraryRepository();
      final packageService = ThemePackageService(
        themesDirProvider: () async => p.join(tempDir.path, 'themes'),
      );

      late ProviderContainer container;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            launcherGatewayProvider.overrideWithValue(fakeGateway),
            gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
            themePackageServiceProvider.overrideWithValue(packageService),
          ],
          child: MaterialApp(
            home: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                final state = ref.watch(libraryControllerProvider);
                return Scaffold(
                  body: state.status == LibraryStatus.ready
                      ? const ThemeManagerDialog()
                      : const SizedBox.shrink(),
                );
              },
            ),
          ),
        ),
      );

      await tester.runAsync(
        () => container.read(libraryControllerProvider.notifier).initialize(),
      );
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        final s = container.read(libraryControllerProvider);
        if (s.status == LibraryStatus.ready &&
            !s.isSyncing &&
            find.text('Onda Default (Wireframe)').evaluate().isNotEmpty) {
          break;
        }
      }
      await tester.pumpAndSettle();

      expect(find.text('TEMAS & EDITOR DE CORES'), findsOneWidget);
      expect(find.text('Onda Default (Wireframe)'), findsOneWidget);

      // Trigger SAF import via button tap.
      await tester.tap(find.text('Importar Tema (.zip / .ondatheme)'));
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (container.read(libraryControllerProvider).theme.id ==
                'retro_deck' &&
            find
                .text('Tema "Retro Deck" importado e ativado!')
                .evaluate()
                .isNotEmpty &&
            find.byType(LinearProgressIndicator).evaluate().isEmpty &&
            find.byType(CircularProgressIndicator).evaluate().isEmpty) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 250)),
          );
          await tester.pump();
          break;
        }
      }
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Retro Deck'),
        120,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.pumpAndSettle();

      expect(container.read(libraryControllerProvider).theme.id, 'retro_deck');
      expect(find.text('Retro Deck'), findsWidgets);

      // Switch to Color Editor tab and test HSV/Hex edit + Save + Restore Default.
      await tester.tap(find.text('[R1] Editor de Cores'));
      await tester.pumpAndSettle();
      expect(find.text('Matiz (H)'), findsOneWidget);
      expect(find.text('Salvar Cores'), findsOneWidget);
      expect(find.text('Restaurar Padrão'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '#FF5370');
      await tester.tap(find.text('Aplicar Hex'));
      await tester.pump();

      await tester.tap(find.text('Salvar Cores'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (container.read(libraryControllerProvider).theme.colors['primary'] ==
            0xFFFF5370) {
          break;
        }
      }
      expect(
        container.read(libraryControllerProvider).theme.colors['primary'],
        0xFFFF5370,
      );

      await tester.tap(find.text('Restaurar Padrão'));
      for (var i = 0; i < 40; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump();
        if (container.read(libraryControllerProvider).theme.colors['primary'] ==
            0xFF1E1B2E) {
          break;
        }
      }
      expect(
        container.read(libraryControllerProvider).theme.colors['primary'],
        0xFF1E1B2E,
      );
    });
  });

  group('Built-in PS3 XMB layout & XrossMediaBar navigation', () {
    testWidgets(
      'appears in theme manager menu, activates cleanly, and navigates via D-Pad',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        LifecycleMemoryManager.instance.install();

        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_ps3_xmb_test_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });

        final fakeGateway = _FakeLauncherGateway(
          installedApps: const [
            InstalledApp(
              packageName: 'com.test.alpha',
              label: 'Alpha Game',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.test.beta',
              label: 'Beta Port',
              isGame: true,
            ),
          ],
        );
        final fakeRepo = _InMemoryGameLibraryRepository();
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );
        const fakeCandidate = MetadataCandidate(
          provider: 'Steam',
          externalId: '1234',
          title: 'Alpha Game Remastered',
          description: 'Clássico de ação 16-bit com fases inéditas.',
          developer: 'Onda Studio',
          releaseYear: '2026',
        );
        final metadataService = GameMetadataService(
          searchOverride: (query, {steamGridDbApiKey}) async => const [
            fakeCandidate,
          ],
          detailsOverride: (candidate, {steamGridDbApiKey}) async =>
              fakeCandidate,
          mediaDirProvider: () async => tempThemesDir.path,
        );

        late ProviderContainer container;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(fakeGateway),
              gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
              themePackageServiceProvider.overrideWithValue(packageService),
              gameMetadataServiceProvider.overrideWithValue(metadataService),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.categories.isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        // Open Theme Manager directly from HUD button and verify PSP XMB is built-in.
        await tester.tap(find.text('Layouts & Cores'));
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find
              .text('PSP XMB (PlayStation Portable)')
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(find.text('PSP XMB (PlayStation Portable)'), findsOneWidget);
        expect(find.text('Ativar'), findsWidgets);

        // Activate PSP XMB (first inactive built-in theme) from the menu.
        await tester.tap(find.text('Ativar').first);
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (container.read(libraryControllerProvider).theme.id == 'psp_xmb') {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(container.read(libraryControllerProvider).theme.id, 'psp_xmb');

        // Close manager dialog to view the active PSP XMB screen.
        await tester.tap(find.text('Fechar [B]'));
        await tester.pumpAndSettle();

        expect(find.text('Memory Stick™'), findsNothing);
        expect(find.text(': Options'), findsOneWidget);
        expect(find.text('Jogo'), findsOneWidget);
        expect(find.text('Recentes'), findsNothing);
        expect(find.text('Android'), findsNothing);
        expect(find.text('Alpha Game'), findsOneWidget);
        expect(find.text('BETA PORT'), findsOneWidget);
        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.test.alpha',
        );

        // Navigate vertically down along the PSP spine via D-Pad.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.test.beta',
        );
        expect(find.text('Beta Port'), findsOneWidget);

        // Open on-screen Options drawer from △ : Options button.
        await tester.tap(find.text(': Options'));
        await tester.pumpAndSettle();
        expect(find.text('OPTIONS'), findsOneWidget);
        expect(find.text('Layouts & Cores'), findsOneWidget);
        expect(find.text('Retirar da Biblioteca'), findsOneWidget);

        // Remove focused test app ('Beta Port') from the library.
        await tester.tap(find.text('Retirar da Biblioteca'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (container.read(libraryControllerProvider).totalGames == 1) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(container.read(libraryControllerProvider).totalGames, 1);

        // Open Playnite-style Metadata Editor for remaining game ('Alpha Game').
        await tester.tap(find.text(': Options'));
        await tester.pumpAndSettle();
        expect(find.text('Editar Jogo & Metadados'), findsOneWidget);

        await tester.tap(find.text('Editar Jogo & Metadados'));
        await tester.pumpAndSettle();
        expect(find.text('EDITAR JOGO & METADADOS (PLAYNITE)'), findsOneWidget);

        // Search online metadata (mocked Steam API) and apply to game.
        await tester.tap(find.text('Buscar Metadados'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find.text('Baixar & Aplicar').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(find.text('Baixar & Aplicar'), findsOneWidget);

        await tester.tap(find.text('Baixar & Aplicar'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          if (find
              .textContaining('Metadados e mídias aplicados')
              .evaluate()
              .isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(
          find.textContaining('Metadados e mídias aplicados'),
          findsOneWidget,
        );

        await tester.tap(find.text('Fechar [B]'));
        await tester.pumpAndSettle();

        final updatedGame = container
            .read(libraryControllerProvider)
            .categories
            .expand((c) => c.games)
            .first;
        expect(updatedGame.title, 'Alpha Game Remastered');
        expect(
          updatedGame.description,
          'Clássico de ação 16-bit com fases inéditas.',
        );
        expect(updatedGame.titleCustomized, isTrue);
        expect(find.text('Alpha Game Remastered'), findsWidgets);
        expect(
          find.text('Clássico de ação 16-bit com fases inéditas.'),
          findsOneWidget,
        );
      },
    );
  });

  group('Folder-only APK & game scanning', () {
    testWidgets(
      'does not auto-import phone APKs by default and scans only the chosen SAF folder',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        LifecycleMemoryManager.instance.install();

        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_folder_test_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });

        final fakeGateway = _FakeLauncherGateway(
          installedApps: const [
            InstalledApp(
              packageName: 'com.phone.gmail',
              label: 'Gmail',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.folder.game',
              label: 'Folder APK Game',
              isGame: true,
            ),
          ],
          pickedDirectory: const SafEntry(
            uri: 'content://tree/games',
            name: 'MeusJogos',
            isDirectory: true,
          ),
          directoryEntries: const [
            SafEntry(
              uri: 'content://tree/games/doc/1',
              name: 'FolderGame.apk',
              isDirectory: false,
              apkPackageName: 'com.folder.game',
              apkLabel: 'Folder APK Game',
              apkInstalled: true,
            ),
            SafEntry(
              uri: 'content://tree/games/doc/2',
              name: 'Sonic.iso',
              isDirectory: false,
            ),
            SafEntry(
              uri: 'content://tree/games/doc/3',
              name: 'readme.txt',
              isDirectory: false,
            ),
          ],
        );
        final fakeRepo = _InMemoryGameLibraryRepository(
          initialSettings: const LauncherSettings(reduceMotion: true),
        );
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );

        late ProviderContainer container;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(fakeGateway),
              gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
              themePackageServiceProvider.overrideWithValue(packageService),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.lastSyncAt != null) {
            break;
          }
        }
        await tester.pumpAndSettle();

        // Phone APKs must NOT be auto-imported when no folder is configured.
        expect(container.read(libraryControllerProvider).totalGames, 0);
        expect(find.text('Gmail'), findsNothing);

        // User chooses the SAF games folder -> only APKs & ROMs inside it load.
        await tester.runAsync(
          () => container
              .read(libraryControllerProvider.notifier)
              .pickAndSyncGamesFolder(),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (!s.isSyncing && s.totalGames == 2) {
            break;
          }
        }
        await tester.pumpAndSettle();

        final state = container.read(libraryControllerProvider);
        expect(state.settings.gamesFolderUri, 'content://tree/games');
        expect(state.settings.gamesFolderName, 'MeusJogos');
        expect(state.totalGames, 2);
        expect(
          state.categories.map((c) => c.title),
          isNot(contains('Recentes')),
        );
        expect(
          state.categories.map((c) => c.title),
          isNot(contains('Android')),
        );
        expect(state.categories.first.title, 'Jogos');
        expect(
          state.categories.first.games.map((g) => g.title),
          containsAll(['Folder APK Game', 'Sonic']),
        );
        expect(find.text('Gmail'), findsNothing);
      },
    );
  });

  group('Installed app picker search & distinct theme backgrounds', () {
    testWidgets(
      'default theme uses OndaGridBackground, PSP uses ShaderBackground, and picker filters/toggles installed apps',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        LifecycleMemoryManager.instance.install();

        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_picker_bg_test_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });

        final fakeGateway = _FakeLauncherGateway(
          installedApps: const [
            InstalledApp(
              packageName: 'com.phone.gmail',
              label: 'Gmail',
              isGame: false,
            ),
            InstalledApp(
              packageName: 'com.game.zelda',
              label: 'Zelda Mobile',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.game.hollow',
              label: 'Hollow Knight Port',
              isGame: true,
            ),
          ],
        );
        final fakeRepo = _InMemoryGameLibraryRepository(
          initialSettings: const LauncherSettings(
            reduceMotion: false,
            autoImportGames: false,
          ),
        );
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );

        late ProviderContainer container;

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(fakeGateway),
              gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
              themePackageServiceProvider.overrideWithValue(packageService),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.lastSyncAt != null) {
            break;
          }
        }
        await tester.pumpAndSettle();

        // Default theme ("Onda Default (Wireframe)") must show OndaGridBackground
        // rather than the PSP silk wave ShaderBackground.
        expect(
          container.read(libraryControllerProvider).theme.id,
          'wireframe_debug',
        );
        expect(find.byType(OndaGridBackground), findsOneWidget);
        expect(find.byType(ShaderBackground), findsNothing);
        expect(container.read(libraryControllerProvider).totalGames, 0);

        // Open installed game/app selector from empty state button.
        expect(find.text('Selecionar Jogos [X]'), findsOneWidget);
        await tester.tap(find.text('Selecionar Jogos [X]'));
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (find.text('Zelda Mobile').evaluate().isNotEmpty) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(find.text('SELECIONAR JOGOS & APPS INSTALADOS'), findsOneWidget);
        expect(find.text('Gmail'), findsOneWidget);
        expect(find.text('Zelda Mobile'), findsOneWidget);
        expect(find.text('Hollow Knight Port'), findsOneWidget);

        // Search filters the installed apps list.
        await tester.enterText(find.byType(TextField), 'Zelda');
        await tester.pumpAndSettle();
        final dialogZelda = find.descendant(
          of: find.byType(Dialog),
          matching: find.text('Zelda Mobile'),
        );
        expect(dialogZelda, findsOneWidget);
        expect(find.text('Gmail'), findsNothing);
        expect(find.text('Hollow Knight Port'), findsNothing);

        // Tap to add 'Zelda Mobile' to the library.
        await tester.tap(dialogZelda);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (container.read(libraryControllerProvider).totalGames == 1) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(container.read(libraryControllerProvider).totalGames, 1);
        expect(find.text('✓ Na Biblioteca [A]'), findsOneWidget);

        // Tap again to remove 'Zelda Mobile' from the library.
        await tester.tap(dialogZelda);
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump();
          if (container.read(libraryControllerProvider).totalGames == 0) {
            break;
          }
        }
        await tester.pumpAndSettle();
        expect(container.read(libraryControllerProvider).totalGames, 0);

        // Close picker dialog and activate PSP XMB theme -> verify distinct background.
        await tester.tap(find.text('Fechar [B]'));
        await tester.pumpAndSettle();

        await tester.runAsync(
          () => container
              .read(libraryControllerProvider.notifier)
              .activateTheme('psp_xmb'),
        );
        for (var i = 0; i < 40; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
          if (container.read(libraryControllerProvider).theme.id == 'psp_xmb') {
            break;
          }
        }
        await tester.pump(const Duration(milliseconds: 50));

        expect(container.read(libraryControllerProvider).theme.id, 'psp_xmb');
        expect(find.byType(ShaderBackground), findsOneWidget);
        expect(find.byType(OndaGridBackground), findsNothing);
      },
    );
  });

  group('Auto-Updater GitHub Releases', () {
    test('parseBuildNumberFromTag extracts CI run_number accurately', () {
      expect(AppUpdateService.parseBuildNumberFromTag('v1.0.14'), 14);
      expect(AppUpdateService.parseBuildNumberFromTag('v0.1.3'), 3);
      expect(AppUpdateService.parseBuildNumberFromTag('1.0.42+42'), 42);
      expect(AppUpdateService.parseBuildNumberFromTag('build-7'), 7);
      expect(AppUpdateService.parseBuildNumberFromTag(''), isNull);
    });

    test('cleanupStaleUpdates removes temporary APKs safely', () async {
      final tempDir = await Directory.systemTemp.createTemp(
        'ondadeck_update_cleanup_',
      );
      try {
        final stale = File(p.join(tempDir.path, 'old.apk'));
        final active = File(p.join(tempDir.path, 'current.apk'));
        await stale.writeAsString('stale');
        await active.writeAsString('active');

        final gateway = _FakeLauncherGateway();
        final service = AppUpdateService(
          gateway: gateway,
          updatesDirectory: tempDir,
        );

        await service.cleanupStaleUpdates(exceptPath: active.path);
        expect(await stale.exists(), isFalse);
        expect(await active.exists(), isTrue);

        await service.cleanupStaleUpdates();
        expect(await active.exists(), isFalse);
      } finally {
        if (await tempDir.exists()) {
          await tempDir.delete(recursive: true);
        }
      }
    });

    testWidgets(
      'AppUpdateDialog shows progress bar and triggers native installApk',
      (tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);

        final gateway = _FakeLauncherGateway();
        const updateInfo = AppUpdateInfo(
          currentVersion: '1.0.0+1',
          currentBuildNumber: 1,
          latestTag: 'v1.0.12',
          latestBuildNumber: 12,
          releaseName: 'PixelBar v1.0.12 (Android arm64)',
          releaseNotes: 'Correções e melhorias no auto-updater.',
          downloadUrl:
              'https://github.com/Nathan-Dev-udia/PixelBar/releases/download/v1.0.12/PixelBar-arm64.apk',
          assetName: 'PixelBar-arm64.apk',
          assetSizeBytes: 10 * 1024 * 1024,
          hasUpdate: true,
        );

        var allowComplete = false;
        final service = AppUpdateService(
          gateway: gateway,
          packageInfoLoader: () async => PackageInfo(
            appName: 'OndaDeck',
            packageName: 'com.ondapixel.ondadeck',
            version: '1.0.0',
            buildNumber: '1',
          ),
          downloadOverride: (info, {onProgress}) async {
            onProgress?.call(0.5, 5 * 1024 * 1024, 10 * 1024 * 1024);
            while (!allowComplete) {
              await Future<void>.delayed(const Duration(milliseconds: 10));
            }
            onProgress?.call(1.0, 10 * 1024 * 1024, 10 * 1024 * 1024);
            return gateway.installApk(
              '/tmp/ondadeck_updates/PixelBar-arm64.apk',
            );
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => ElevatedButton(
                  onPressed: () => showDialog<void>(
                    context: context,
                    builder: (_) => AppUpdateDialog(
                      updateInfo: updateInfo,
                      updateService: service,
                    ),
                  ),
                  child: const Text('Abrir Update'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Abrir Update'));
        await tester.pumpAndSettle();

        expect(find.text('ATUALIZAÇÃO DISPONÍVEL'), findsOneWidget);
        expect(find.text('v1.0.12'), findsOneWidget);
        expect(find.text('Atualizar Agora'), findsOneWidget);

        await tester.tap(find.text('Atualizar Agora'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 20));

        expect(find.text('BAIXANDO ATUALIZAÇÃO'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);
        expect(find.textContaining('50%'), findsOneWidget);

        allowComplete = true;
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();

        expect(gateway.installedApkPaths, [
          '/tmp/ondadeck_updates/PixelBar-arm64.apk',
        ]);
        expect(find.text('BAIXANDO ATUALIZAÇÃO'), findsNothing);
      },
    );

    testWidgets(
      'Settings manual update check opens AppUpdateDialog when release is newer',
      (tester) async {
        tester.view.physicalSize = const Size(1920, 1080);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        registerDefaultThemes();
        LifecycleMemoryManager.instance.install();

        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_updater_themes_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });

        final gateway = _FakeLauncherGateway();
        final repo = _InMemoryGameLibraryRepository(
          initialSettings: const LauncherSettings(
            reduceMotion: true,
            autoImportGames: false,
          ),
        );
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );
        var startupChecked = false;
        final service = AppUpdateService(
          gateway: gateway,
          checkOverride: () async {
            if (!startupChecked) {
              startupChecked = true;
              return const AppUpdateInfo(
                currentVersion: '1.0.0+1',
                currentBuildNumber: 1,
                latestTag: 'v1.0.1',
                latestBuildNumber: 1,
                releaseName: 'PixelBar v1.0.1',
                releaseNotes: '',
                downloadUrl: null,
                assetName: 'PixelBar-arm64.apk',
                assetSizeBytes: null,
                hasUpdate: false,
              );
            }
            return const AppUpdateInfo(
              currentVersion: '1.0.0+1',
              currentBuildNumber: 1,
              latestTag: 'v1.0.25',
              latestBuildNumber: 25,
              releaseName: 'PixelBar v1.0.25 (Android arm64)',
              releaseNotes: 'Auto-update via GitHub Releases.',
              downloadUrl:
                  'https://github.com/Nathan-Dev-udia/PixelBar/releases/download/v1.0.25/PixelBar-arm64.apk',
              assetName: 'PixelBar-arm64.apk',
              assetSizeBytes: 22 * 1024 * 1024,
              hasUpdate: true,
            );
          },
        );

        late ProviderContainer container;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(gateway),
              gameLibraryRepositoryProvider.overrideWithValue(repo),
              themePackageServiceProvider.overrideWithValue(packageService),
              appUpdateServiceProvider.overrideWithValue(service),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (startupChecked &&
              s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.lastSyncAt != null) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(find.text('ATUALIZAÇÃO DISPONÍVEL'), findsNothing);

        await tester.sendKeyEvent(LogicalKeyboardKey.gameButtonStart);
        await tester.pumpAndSettle();

        expect(find.text('Verificar Atualizações'), findsOneWidget);
        await tester.tap(find.text('Verificar Atualizações'));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 40)),
        );
        await tester.pumpAndSettle();

        expect(find.text('ATUALIZAÇÃO DISPONÍVEL'), findsOneWidget);
        expect(find.text('v1.0.25'), findsOneWidget);
      },
    );
  });

  group('Multi-source Metadata & Immediate Startup Gamepad Focus', () {
    test(
      'parses Nintendo Europe catalog JSON with PT-BR description and art',
      () {
        final raw = {
          'response': {
            'docs': [
              {
                'fs_id': '1173332',
                'title': 'Super Mario Odyssey',
                'system_names_txt': ['Nintendo Switch'],
                'product_catalog_description_s':
                    'Explora reinos incríveis com o Mario e o Cappy.',
                'publisher': 'Nintendo',
                'dates_released_dts': ['2017-10-27T00:00:00Z'],
                'image_url':
                    'https://www.nintendo.com/eu/media/images/packshot.jpg',
                'image_url_sq_s':
                    'https://www.nintendo.com/eu/media/images/square.jpg',
                'image_url_h2x1_s':
                    'https://www.nintendo.com/eu/media/images/banner.jpg',
              },
            ],
          },
        };

        final items = GameMetadataService.parseNintendoResponse(raw);
        expect(items, hasLength(1));
        final mario = items.first;
        expect(mario.provider, 'Nintendo (Nintendo Switch)');
        expect(mario.title, 'Super Mario Odyssey');
        expect(mario.releaseYear, '2017');
        expect(mario.developer, 'Nintendo');
        expect(mario.description, contains('Mario e o Cappy'));
        expect(mario.coverUrl, endsWith('packshot.jpg'));
        expect(mario.iconUrl, endsWith('square.jpg'));
        expect(mario.bannerUrl, endsWith('banner.jpg'));
      },
    );

    test('parses Wikipedia PT/EN game articles for PS2/PS3 exclusives', () {
      final raw = {
        'query': {
          'pages': {
            '1080841': {
              'pageid': 1080841,
              'index': 1,
              'title': 'God of War II (jogo eletrônico)',
              'extract':
                  'God of War II é um jogo eletrônico de ação-aventura desenvolvido pela Santa Monica Studio e publicado pela Sony Computer Entertainment para PlayStation 2 em 2007.',
              'original': {
                'source':
                    'https://upload.wikimedia.org/wikipedia/pt/7/7e/God_of_War_2_capa.png',
              },
              'thumbnail': {
                'source':
                    'https://upload.wikimedia.org/wikipedia/pt/thumb/God_of_War_2_capa.png',
              },
            },
            '9999999': {
              'pageid': 9999999,
              'index': 2,
              'title': 'Greek Mythology Book',
              'extract': 'A history book about ancient Greece written in 1980.',
            },
          },
        },
      };

      final items = GameMetadataService.parseWikipediaResponse(raw, lang: 'pt');
      expect(items, hasLength(1));
      final gow = items.first;
      expect(gow.provider, 'Wikipedia PT');
      expect(gow.title, 'God of War II');
      expect(gow.releaseYear, '2007');
      expect(gow.developer, 'Santa Monica Studio');
      expect(gow.coverUrl, contains('God_of_War_2_capa.png'));
    });

    test('rankAndDeduplicateCandidates ranks exact console matches first', () {
      final ranked = GameMetadataService.rankAndDeduplicateCandidates(
        'God of War Collection',
        const [
          MetadataCandidate(
            provider: 'Steam',
            externalId: '1',
            title: 'God of War',
            coverUrl: 'https://example.com/1.jpg',
          ),
          MetadataCandidate(
            provider: 'Wikipedia PT',
            externalId: 'pt:2',
            title: 'God of War Collection',
            coverUrl: 'https://example.com/2.jpg',
            description: 'Coletânea remasterizada de PS2 para PS3.',
          ),
          MetadataCandidate(
            provider: 'Wikipedia PT',
            externalId: 'pt:2',
            title: 'God of War Collection',
          ),
        ],
      );

      expect(ranked, hasLength(2));
      expect(ranked.first.title, 'God of War Collection');
    });

    testWidgets(
      'first D-Pad press navigates immediately after startup in PSP XMB theme',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        registerDefaultThemes();
        LifecycleMemoryManager.instance.install();

        final tempThemesDir = Directory.systemTemp.createTempSync(
          'ondadeck_startup_focus_',
        );
        addTearDown(() {
          if (tempThemesDir.existsSync()) {
            tempThemesDir.deleteSync(recursive: true);
          }
        });

        final fakeGateway = _FakeLauncherGateway(
          installedApps: const [
            InstalledApp(
              packageName: 'com.ps2.gow',
              label: 'God of War Collection',
              isGame: true,
            ),
            InstalledApp(
              packageName: 'com.nintendo.mario',
              label: 'Super Mario Galaxy',
              isGame: true,
            ),
          ],
        );
        final fakeRepo = _InMemoryGameLibraryRepository(
          initialSettings: const LauncherSettings(
            activeThemeId: 'psp_xmb',
            reduceMotion: true,
            autoImportGames: true,
          ),
        );
        final packageService = ThemePackageService(
          themesDirProvider: () async => tempThemesDir.path,
        );

        late ProviderContainer container;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              launcherGatewayProvider.overrideWithValue(fakeGateway),
              gameLibraryRepositoryProvider.overrideWithValue(fakeRepo),
              themePackageServiceProvider.overrideWithValue(packageService),
            ],
            child: Consumer(
              builder: (context, ref, child) {
                container = ProviderScope.containerOf(context);
                return const OndaDeckApp();
              },
            ),
          ),
        );

        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 25)),
          );
          await tester.pump();
          final s = container.read(libraryControllerProvider);
          if (s.status == LibraryStatus.ready &&
              !s.isSyncing &&
              s.theme.id == 'psp_xmb' &&
              s.totalGames == 2) {
            break;
          }
        }
        await tester.pumpAndSettle();

        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.ps2.gow',
        );

        // A single D-Pad Down press must immediately advance focus to the 2nd game.
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();

        expect(
          container.read(libraryControllerProvider).focusedGameId,
          'pkg:com.nintendo.mario',
        );
      },
    );
  });
}
