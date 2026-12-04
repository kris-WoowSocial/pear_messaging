import 'dart:convert';

import 'package:cryptography/cryptography.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:get/get.dart';

import 'api_service.dart';
import 'identity_service.dart';
import 'local_storage_service.dart';
import 'membership_service.dart';

/// License redemption service — uploads a sealed `.vantlic` file to
/// POST /api/license/redeem and activates Premium locally.
///
/// Client-side guarantees:
///  - File is validated before upload (VANTLIC1 magic, <= 4 KB)
///  - The redeem request is signed with the device identity key, binding
///    this device to that exact file
///  - The returned entitlement is verified against the server's Ed25519
///    license-signing key (fetched once over the TLS-pinned API client and
///    cached in secure storage) before it is trusted
///  - The entitlement is persisted in flutter_secure_storage
class LicenseService extends GetxService {
  static const _magic = 'VANTLIC1';
  static const _maxFileBytes = 4096;
  static const _secureEntitlementKey = 'vant_license_entitlement';
  static const _securePubkeyKey = 'vant_license_signing_pubkey';
  static const _entitlementDomain = 'vant-lic-ent';

  final FlutterSecureStorage _secure = const FlutterSecureStorage();

  Future<LicenseService> init() async {
    debugPrint('✅ LicenseService initialized');
    return this;
  }

  /// Whether a stored entitlement is still valid.
  Future<DateTime?> entitlementExpiry() async {
    final raw = await _secure.read(key: _secureEntitlementKey);
    if (raw == null) return null;
    try {
      final data = jsonDecode(raw) as Map<String, dynamic>;
      final expiresAt = DateTime.parse(data['expiresAt'] as String);
      return DateTime.now().isBefore(expiresAt) ? expiresAt : null;
    } catch (_) {
      return null;
    }
  }

  /// Pick a .vantlic file, redeem it on the server, verify the signed
  /// entitlement, persist it, and activate Premium.
  /// `onUploading` fires right before the network request so the UI can
  /// show progress while the server verifies + redeems.
  /// Returns a user-facing result message — errors map to friendly text.
  Future<LicenseRedeemResult> pickAndRedeem({
    void Function()? onUploading,
  }) async {
    // ── Pick file ──
    // FileType.any is required: Android's SAF picker throws a PlatformException
    // for unregistered custom extensions like .vantlic. We validate the
    // extension + VANTLIC1 magic ourselves below.
    PlatformFile file;
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.any,
        withData: true,
      );
      if (picked == null || picked.files.isEmpty) {
        return LicenseRedeemResult.cancelled();
      }
      file = picked.files.first;
    } catch (e) {
      debugPrint('⚠️ License file pick failed: $e');
      return LicenseRedeemResult.error('Could not open the file picker');
    }
    if (file.extension?.toLowerCase() != 'vantlic') {
      return LicenseRedeemResult.error('Please choose a .vantlic license file');
    }
    final bytes = file.bytes;
    if (bytes == null) {
      return LicenseRedeemResult.error('Could not read the selected file');
    }

    // ── Client-side validation ──
    if (bytes.length > _maxFileBytes) {
      return LicenseRedeemResult.error('This file is not a Vant license');
    }
    final magic = utf8.encode(_magic);
    if (bytes.length < magic.length + 44 ||
        !_startsWith(bytes, magic)) {
      return LicenseRedeemResult.error('This file is not a Vant license');
    }

    // ── Sign proof-of-possession ──
    final storage = Get.find<LocalStorageService>();
    final deviceId = storage.deviceId;
    if (deviceId == null || deviceId.isEmpty) {
      return LicenseRedeemResult.error('Device identity not ready yet');
    }
    final fileHash = (await Sha256().hash(bytes)).bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    final identity = Get.find<IdentityService>();
    // TEMP debug — compare the signing key's fingerprint with the server's
    // bound identity bundle to find key divergence.
    final bundle = identity.identityBundle;
    if (bundle != null && bundle.length == 65) {
      final edPub = bundle.sublist(33, 65)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
      debugPrint('🔑 License redeem signing key: $edPub');
    } else {
      debugPrint('🔑 License redeem: no identity bundle present');
    }
    debugPrint('🔑 License file hash: $fileHash');
    final sig = await identity.signLicenseRedeem(deviceId, fileHash);
    if (sig == null) {
      return LicenseRedeemResult.error(
        'Device identity not ready yet — try again in a moment',
      );
    }

    // ── Redeem on server ──
    onUploading?.call();
    Map<String, dynamic> data;
    try {
      data = await ApiService.to.redeemLicense(
        deviceId,
        base64Encode(bytes),
        sig,
      );
    } catch (e) {
      final msg = e.toString();
      if (msg.contains('LICENSE_ALREADY_REDEEMED')) {
        return LicenseRedeemResult.alreadyRedeemed();
      }
      return LicenseRedeemResult.error(
        'Could not redeem the license — check your connection and try again',
      );
    }

    // Same-device retry — the license was already consumed HERE. If the
    // device lost Premium since (reinstall / cleared data) the server
    // still returns its entitlement — restore it, but flag the result so
    // the UI says "restored", not "activated".
    final wasAlreadyRedeemed = data['alreadyRedeemed'] == true;

    final entitlement = data['entitlement'] as Map<String, dynamic>?;
    if (entitlement == null) {
      return LicenseRedeemResult.error('Unexpected server response');
    }
    final expiresAt = DateTime.tryParse('${entitlement['expiresAt']}');
    final certSig = '${entitlement['sig']}';
    if (expiresAt == null || certSig.isEmpty || '${entitlement['deviceId']}' != deviceId) {
      return LicenseRedeemResult.error('Unexpected server response');
    }

    // ── Verify the entitlement signature before trusting it ──
    final verified = await _verifyEntitlement(deviceId, expiresAt, certSig);
    if (!verified) {
      return LicenseRedeemResult.error(
        'Could not verify the entitlement signature',
      );
    }

    // ── Persist + activate ──
    await _secure.write(
      key: _secureEntitlementKey,
      value: jsonEncode({
        'deviceId': deviceId,
        'tier': 'premium',
        'expiresAt': expiresAt.toIso8601String(),
        'sig': certSig,
      }),
    );
    await Get.find<MembershipService>().activateLicensePremium(
      expiry: expiresAt,
      purchaseId: 'license_$fileHash'.substring(0, 40),
    );
    return LicenseRedeemResult.success(
      expiresAt,
      wasAlreadyRedeemed: wasAlreadyRedeemed,
    );
  }

  bool _startsWith(Uint8List bytes, List<int> prefix) {
    for (var i = 0; i < prefix.length; i++) {
      if (bytes[i] != prefix[i]) return false;
    }
    return true;
  }

  /// Verify Ed25519("vant-lic-ent"|deviceId|premium|expiresAt) against the
  /// server's license-signing key. The key is fetched once over the TLS-
  /// pinned API client and cached in secure storage (TOFU).
  Future<bool> _verifyEntitlement(
    String deviceId,
    DateTime expiresAt,
    String sigBase64,
  ) async {
    try {
      var pubB64 = await _secure.read(key: _securePubkeyKey);
      if (pubB64 == null) {
        final data = await ApiService.to.getLicenseSigningKey();
        pubB64 = data['publicKey'] as String?;
        if (pubB64 == null || pubB64.isEmpty) return false;
        await _secure.write(key: _securePubkeyKey, value: pubB64);
      }
      final payload = utf8.encode(
        '$_entitlementDomain|$deviceId|premium|${expiresAt.toIso8601String()}',
      );
      return await Ed25519().verify(
        payload,
        signature: Signature(
          base64Decode(sigBase64),
          publicKey:
              SimplePublicKey(base64Decode(pubB64), type: KeyPairType.ed25519),
        ),
      );
    } catch (e) {
      debugPrint('⚠️ Entitlement verification failed: $e');
      return false;
    }
  }
}

/// Result wrapper for UI messaging.
class LicenseRedeemResult {
  final bool ok;
  final bool isCancelled;
  final bool isAlreadyRedeemed;
  final bool wasRestored;
  final String? errorMessage;
  final DateTime? expiresAt;

  LicenseRedeemResult._({
    required this.ok,
    this.isCancelled = false,
    this.isAlreadyRedeemed = false,
    this.wasRestored = false,
    this.errorMessage,
    this.expiresAt,
  });

  factory LicenseRedeemResult.success(DateTime expiresAt,
          {bool wasAlreadyRedeemed = false}) =>
      LicenseRedeemResult._(
          ok: true, expiresAt: expiresAt, wasRestored: wasAlreadyRedeemed);
  factory LicenseRedeemResult.cancelled() =>
      LicenseRedeemResult._(ok: false, isCancelled: true);
  factory LicenseRedeemResult.alreadyRedeemed() =>
      LicenseRedeemResult._(ok: false, isAlreadyRedeemed: true);
  factory LicenseRedeemResult.error(String message) =>
      LicenseRedeemResult._(ok: false, errorMessage: message);
}
