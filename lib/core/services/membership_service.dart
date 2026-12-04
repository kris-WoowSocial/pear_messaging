import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_service.dart';

class MembershipService extends GetxService {
  static const String _installDateKey = 'app_install_date';
  static const String _membershipStatusKey = 'membership_status';
  static const String _membershipPlanKey = 'membership_plan';
  static const String _membershipTypeKey = 'membership_type';
  static const String _membershipExpiryKey = 'membership_expiry_date';
  static const String _membershipPurchaseDateKey = 'membership_purchase_date';

  static const String _typeSubscription = 'subscription';
  static const String _typeLicense = 'license';

  static const int _freeMediaDays = 7;

  late SharedPreferences _prefs;

  final RxString status = 'free'.obs;
  final RxString plan = ''.obs;
  final RxString membershipType = ''.obs;
  final Rx<DateTime?> expiryDate = Rx<DateTime?>(null);
  final RxInt daysInstalled = 0.obs;

  Future<MembershipService> init() async {
    _prefs = await SharedPreferences.getInstance();

    if (!_prefs.containsKey(_installDateKey)) {
      await _prefs.setInt(
          _installDateKey, DateTime.now().millisecondsSinceEpoch);
    }

    final installMs = _prefs.getInt(_installDateKey)!;
    daysInstalled.value = DateTime.now()
        .difference(DateTime.fromMillisecondsSinceEpoch(installMs))
        .inDays;

    status.value = _prefs.getString(_membershipStatusKey) ?? 'free';
    plan.value = _prefs.getString(_membershipPlanKey) ?? '';
    membershipType.value = _prefs.getString(_membershipTypeKey) ?? '';

    final expiryMs = _prefs.getInt(_membershipExpiryKey);
    if (expiryMs != null) {
      final expiry = DateTime.fromMillisecondsSinceEpoch(expiryMs);
      expiryDate.value = expiry;
      if (DateTime.now().isAfter(expiry)) {
        await _expireMembership();
      }
    }

    debugPrint(
        '✅ MembershipService initialized - status: ${status.value}, daysInstalled: ${daysInstalled.value}');
    return this;
  }

  bool get isPremium =>
      status.value == 'premium' &&
      (expiryDate.value == null || DateTime.now().isBefore(expiryDate.value!));

  bool get canShareMedia {
    if (isPremium) return true;
    return daysInstalled.value < _freeMediaDays;
  }

  bool get canMakeCalls {
    if (isPremium) return true;
    return daysInstalled.value < _freeMediaDays;
  }

  int get freeMediaDaysRemaining {
    if (isPremium) return -1;
    final remaining = _freeMediaDays - daysInstalled.value;
    return remaining > 0 ? remaining : 0;
  }

  int get membershipDaysRemaining {
    if (!isPremium || expiryDate.value == null) return 0;
    return expiryDate.value!.difference(DateTime.now()).inDays;
  }

  String get statusLabel {
    if (isPremium) {
      return plan.value == '1_year' ? '1-Year Premium' : '6-Month Premium';
    }
    return 'Free Plan';
  }

  String get statusDescription {
    if (isPremium) {
      if (membershipType.value == _typeSubscription) {
        return 'Active · Renews automatically';
      }
      if (expiryDate.value != null) {
        final d = expiryDate.value!;
        return 'Expires ${d.day}/${d.month}/${d.year} · $membershipDaysRemaining days left';
      }
      return 'Active';
    }
    if (freeMediaDaysRemaining > 0) {
      return '$freeMediaDaysRemaining day${freeMediaDaysRemaining == 1 ? '' : 's'} of free media remaining';
    }
    return 'Upgrade to share photos & videos';
  }

  Future<void> activateMembership({
    required String selectedPlan,
    required String purchaseId,
  }) async {
    final now = DateTime.now();
    // Auto-renewable subscriptions renew indefinitely; use a far-future
    // placeholder so the user is not downgraded when the billing period ends.
    // The authoritative source of truth is the platform receipt, so the app
    // should re-verify via restore purchases or server sync.
    final expiry = now.add(const Duration(days: 365 * 10));

    await _prefs.setString(_membershipStatusKey, 'premium');
    await _prefs.setString(_membershipPlanKey, selectedPlan);
    await _prefs.setString(_membershipTypeKey, _typeSubscription);
    await _prefs.setInt(_membershipExpiryKey, expiry.millisecondsSinceEpoch);
    await _prefs.setInt(_membershipPurchaseDateKey, now.millisecondsSinceEpoch);
    await _prefs.setString('purchase_id', purchaseId);

    status.value = 'premium';
    plan.value = selectedPlan;
    membershipType.value = _typeSubscription;
    expiryDate.value = expiry;

    debugPrint(
        '✅ Membership activated: $selectedPlan, type: subscription, purchaseId: $purchaseId');
  }

  Future<void> restoreMembership({
    required String purchaseId,
    required String selectedPlan,
    required DateTime purchaseDate,
  }) async {
    final now = DateTime.now();
    // For restored auto-renewable subscriptions we do not know the exact next
    // renewal date locally. Use a far-future placeholder and re-verify via the
    // platform receipt / server sync on subsequent launches.
    final expiry = now.add(const Duration(days: 365 * 10));

    await _prefs.setString(_membershipStatusKey, 'premium');
    await _prefs.setString(_membershipPlanKey, selectedPlan);
    await _prefs.setString(_membershipTypeKey, _typeSubscription);
    await _prefs.setInt(_membershipExpiryKey, expiry.millisecondsSinceEpoch);
    await _prefs.setInt(
        _membershipPurchaseDateKey, purchaseDate.millisecondsSinceEpoch);
    await _prefs.setString('purchase_id', purchaseId);

    status.value = 'premium';
    plan.value = selectedPlan;
    membershipType.value = _typeSubscription;
    expiryDate.value = expiry;

    debugPrint(
        '✅ Membership restored: $selectedPlan, type: subscription, purchaseDate: $purchaseDate');
  }

  /// Activate Premium from a redeemed .vantlic license. Unlike
  /// activateMembership (auto-renew subscription), a license has a real
  /// end date — the signed server entitlement is the source of truth.
  Future<void> activateLicensePremium({
    required DateTime expiry,
    required String purchaseId,
  }) async {
    final now = DateTime.now();
    await _prefs.setString(_membershipStatusKey, 'premium');
    await _prefs.setString(_membershipPlanKey, 'license');
    await _prefs.setString(_membershipTypeKey, _typeLicense);
    await _prefs.setInt(_membershipExpiryKey, expiry.millisecondsSinceEpoch);
    await _prefs.setInt(_membershipPurchaseDateKey, now.millisecondsSinceEpoch);
    await _prefs.setString('purchase_id', purchaseId);

    status.value = 'premium';
    plan.value = 'license';
    membershipType.value = _typeLicense;
    expiryDate.value = expiry;

    debugPrint('✅ License premium activated, expires: $expiry');
  }

  Future<void> _expireMembership() async {
    await deactivateMembership();
  }

  Future<void> deactivateMembership() async {
    await _prefs.setString(_membershipStatusKey, 'free');
    await _prefs.remove(_membershipPlanKey);
    await _prefs.remove(_membershipTypeKey);
    await _prefs.remove(_membershipExpiryKey);
    await _prefs.remove(_membershipPurchaseDateKey);
    await _prefs.remove('purchase_id');
    status.value = 'free';
    plan.value = '';
    membershipType.value = '';
    expiryDate.value = null;
    debugPrint('⚠️ Membership deactivated');
  }

  String? get purchaseDateFormatted {
    final ms = _prefs.getInt(_membershipPurchaseDateKey);
    if (ms == null) return null;
    final d = DateTime.fromMillisecondsSinceEpoch(ms);
    return '${d.day}/${d.month}/${d.year}';
  }

  /// Syncs membership from server on app open.
  /// Only hits the API if no active plan is stored locally.
  /// Call this from the main listing screen (ChatListController) in the background.
  Future<void> syncMembershipFromServer(String deviceId) async {
    // Skip if already active locally
    if (isPremium) {
      debugPrint(
          '📋 Membership sync skipped - active plan already in local storage');
      return;
    }

    try {
      debugPrint('🔄 Syncing membership from server for device: $deviceId');

      final data = await ApiService.to.syncMembershipStatus(deviceId);

      if (data['hasActivePlan'] != true) {
        debugPrint('📋 No active plan found on server');
        return;
      }

      final planId = data['planId'] as String? ?? '6_months';
      final purchaseId = data['purchaseId'] as String? ?? 'server_sync';
      final purchaseDateStr = data['purchaseDate'] as String?;
      final expiryDateStr = data['expiryDate'] as String?;

      // Use server expiry date if available, otherwise calculate from purchase date
      if (expiryDateStr != null) {
        final expiry = DateTime.parse(expiryDateStr);
        if (DateTime.now().isBefore(expiry)) {
          await _prefs.setString(_membershipStatusKey, 'premium');
          await _prefs.setString(_membershipPlanKey, planId);
          await _prefs.setString(_membershipTypeKey, _typeSubscription);
          await _prefs.setInt(
              _membershipExpiryKey, expiry.millisecondsSinceEpoch);
          await _prefs.setString('purchase_id', purchaseId);

          if (purchaseDateStr != null) {
            final purchaseDate = DateTime.parse(purchaseDateStr);
            await _prefs.setInt(_membershipPurchaseDateKey,
                purchaseDate.millisecondsSinceEpoch);
          }

          status.value = 'premium';
          plan.value = planId;
          membershipType.value = _typeSubscription;
          expiryDate.value = expiry;

          debugPrint(
              '✅ Membership restored from server: $planId, expires: $expiry');
        } else {
          debugPrint('⚠️ Server plan is expired, not restoring');
        }
      } else if (purchaseDateStr != null) {
        final purchaseDate = DateTime.parse(purchaseDateStr);
        await restoreMembership(
          purchaseId: purchaseId,
          selectedPlan: planId,
          purchaseDate: purchaseDate,
        );
      }
    } catch (e) {
      debugPrint('⚠️ Membership sync error: $e');
    }
  }
}
