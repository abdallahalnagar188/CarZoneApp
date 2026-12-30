import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart' show AuthChangeEvent, AuthState, User;

import '../services/supabase_service.dart';
import 'backend.dart';

/// Who is signed in, wherever the session lives: Supabase, or the backend once this phone moved to it.
class AppAuth {
  AppAuth._();

  static User? get user => Backend.on ? Backend.session.user : SupabaseService.client.auth.currentUser;

  static String? get accessToken =>
      Backend.on ? Backend.session.login?.accessToken : SupabaseService.client.auth.currentSession?.accessToken;

  /// Sign-in, sign-out and token changes. A listener keeps getting them when the phone moves while the app is open.
  static Stream<AuthState> get changes {
    final backend = Backend.maybe;
    if (backend == null) return SupabaseService.client.auth.onAuthStateChange;
    return Stream.multi((out) {
      final subscriptions = [
        if (!Backend.on) SupabaseService.client.auth.onAuthStateChange.where((_) => !Backend.on).listen(out.add, onError: out.addError),
        backend.client.session.changes.listen(out.add),
      ];
      if (Backend.on) out.add(AuthState(AuthChangeEvent.initialSession, Backend.session.login?.session));
      out.onCancel = () => Future.wait(subscriptions.map((s) => s.cancel()));
    });
  }

  static Future<void> signOut() => Backend.on ? Backend.api.signOut() : SupabaseService.client.auth.signOut();
}
