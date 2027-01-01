import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/push/push_service.dart';
import 'design/design.dart';
import 'providers/providers.dart';
import 'router/app_router.dart';

/// The app root.
///
/// No start screen of its own: main() knows who is signed in before the first
/// frame, and until then the browser page (web/index.html) or the phone shows one.
class CnhPaintShopApp extends ConsumerStatefulWidget {
  const CnhPaintShopApp({super.key});

  @override
  ConsumerState<CnhPaintShopApp> createState() => _CnhPaintShopAppState();
}

class _CnhPaintShopAppState extends ConsumerState<CnhPaintShopApp> {
  @override
  void initState() {
    super.initState();
    // Push wiring needs a BuildContext-free hook into the router, which only
    // exists once the first frame is scheduled.
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
  }

  Future<void> _bootstrap() async {
    if (!mounted) return;

    await VBrand.precache(context);
    if (!mounted) return;

    // Deep-links from a tapped notification are routed through the router the
    // app is actually using, so a push can open the exact alert.
    PushService.attachRouter(
      go: (route) {
        if (!mounted) return;
        ref.read(routerProvider).go(route);
      },
      registerToken: (token) async {
        // The token is stored locally and pushed to the server, but only once
        // there is a session to attach it to.
        await ref.read(tokenStoreProvider).saveFcmToken(token);
        if (ref.read(authControllerProvider).isAuthenticated) {
          try {
            await ref.read(authRepositoryProvider).registerFcmToken(token);
          } catch (_) {
            // Best effort — a failed registration only costs notifications.
          }
        }
      },
    );

    // A push that arrives while the app is open should refresh the badges and
    // the alert list rather than leaving stale numbers on screen.
    PushService.onMessage(() {
      if (!mounted) return;
      ref.invalidate(badgeCountsProvider);
      ref.invalidate(alertsProvider);
      ref.invalidate(dashboardProvider);
    });
  }

  @override
  Widget build(BuildContext context) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(themeModeProvider);

    return MaterialApp.router(
      title: 'CNH Paint Shop',
      debugShowCheckedModeBanner: false,
      routerConfig: router,
      theme: VTheme.light(),
      darkTheme: VTheme.dark(),
      themeMode: themeMode,
      // A gentle theme cross-fade rather than a hard cut when the toggle is used.
      themeAnimationDuration: VMotion.base,
      themeAnimationCurve: VMotion.enter,
    );
  }
}
