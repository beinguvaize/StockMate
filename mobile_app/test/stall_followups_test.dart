import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/shop_load_failure.dart';
import 'package:mobile_app/features/hr/data/pay_run.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Session _session(String token) => Session(
      accessToken: token,
      tokenType: 'bearer',
      user: const User(
        id: 'u1',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2026-01-01T00:00:00Z',
      ),
    );

// Follow-ups to the stall wording (web parity: src/lib/serverReach.js,
// src/lib/payrollCommit.js).
void main() {
  group('the "no shop loaded" screen', () {
    test('a stall says the server did not answer', () {
      expect(contactAdminWording(TimeoutException('no answer')).title, "Couldn't reach the server");
      expect(contactAdminWording(const PostgrestException(message: 'upstream request timeout', code: '504')).title,
          "Couldn't reach the server");
    });
    test('a refusal says the sign-in could not be checked, not "no account"', () {
      expect(contactAdminWording(const PostgrestException(message: 'JWT expired', code: 'PGRST301')).title,
          "Couldn't check your sign-in");
      expect(contactAdminWording(const PostgrestException(message: 'permission denied', code: '42501')).title,
          "Couldn't check your sign-in");
    });
    test('no failure: the server said there is no shop', () {
      expect(contactAdminWording(null).title, 'No Business Account');
    });
  });

  group('reading the shop again when the token refreshes after a stall', () {
    final stall = TimeoutException('no answer');
    test('reloads on a new access token, or a session that was not there', () {
      expect(reloadShopAfterRefresh(failure: stall, shopLoaded: false, session: _session('b'), before: _session('a')), isTrue);
      expect(reloadShopAfterRefresh(failure: stall, shopLoaded: false, session: _session('a'), before: null), isTrue);
    });
    test('not for the same token, once a shop is loaded, signed out, or a refusal', () {
      expect(reloadShopAfterRefresh(failure: stall, shopLoaded: false, session: _session('a'), before: _session('a')), isFalse);
      expect(reloadShopAfterRefresh(failure: stall, shopLoaded: true, session: _session('b'), before: _session('a')), isFalse);
      expect(reloadShopAfterRefresh(failure: stall, shopLoaded: false, session: null, before: _session('a')), isFalse);
      expect(reloadShopAfterRefresh(failure: null, shopLoaded: false, session: _session('b'), before: _session('a')), isFalse);
      expect(
          reloadShopAfterRefresh(
              failure: const PostgrestException(message: 'permission denied', code: '42501'),
              shopLoaded: false,
              session: _session('b'),
              before: _session('a')),
          isFalse);
    });
  });

  group('payroll: a slide after a may-saved one', () {
    test('costing failing now keeps "may already be saved"', () {
      expect(payCostFailureText(TimeoutException('x'), maySavedBefore: true),
          'The last slide may already be saved: the server did not confirm it. '
          'This slide could not reach the server, so it sent nothing. '
          'Slide again: if it did go through, nobody is paid twice.');
      expect(payCostFailureText(TimeoutException('x')), kUnreachableText);
    });
    test("23505 on the run's payroll row is saved; any other 23505 is not", () {
      const run = 'r-1';
      PostgrestException dup(String constraint, String key) => PostgrestException(
          message: 'duplicate key value violates unique constraint "$constraint"',
          code: '23505',
          details: 'Key (id)=($key) already exists.');
      expect(isRunAlreadySaved(dup('payroll_pkey', run), run), isTrue);
      // This run's own expense / advance key: its insert rolled back, nothing saved.
      expect(isRunAlreadySaved(dup('expenses_pkey', 'PAY-$run-emp-7'), run), isFalse);
      expect(isRunAlreadySaved(dup('expenses_pkey', 'PAYADV-$run-emp-7'), run), isFalse);
      expect(isRunAlreadySaved(dup('staff_advance_entries_pkey', 'ADVREC-$run-a'), run), isFalse);
      expect(isRunAlreadySaved(dup('payroll_pkey', '$run-x'), run), isFalse);
      // Another key, another run, another constraint: not "Paid".
      expect(isRunAlreadySaved(dup('payroll_pkey', 'r-2'), run), isFalse);
      expect(isRunAlreadySaved(dup('expenses_pkey', 'PAY-r-10-emp'), 'r-1'), isFalse);
      expect(isRunAlreadySaved(dup('expenses_one_per_recurring_day', run), run), isFalse);
      expect(isRunAlreadySaved(const PostgrestException(message: 'duplicate key value', code: '23505'), run), isFalse);
      expect(isRunAlreadySaved(const PostgrestException(message: 'no', code: '42501'), run), isFalse);
    });
  });
}
