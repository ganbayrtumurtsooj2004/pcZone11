import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/center.dart';
import 'centers.dart';
import 'firebase_state.dart';

class CenterStore {
  static const String _centersKey = 'centers_v2';
  static const String _collectionName = 'centers';

  static final ValueNotifier<List<EsportCenter>> centersNotifier =
      ValueNotifier<List<EsportCenter>>(
        List<EsportCenter>.unmodifiable(seedCenters),
      );

  static bool _initialized = false;
  static StreamSubscription<QuerySnapshot<Map<String, dynamic>>>?
      _cloudSubscription;

  static Future<void> initialize() async {
    if (_initialized) return;
    _initialized = true;

    final localCenters = await _loadLocalCenters();

    if (!firebaseAvailable) {
      centersNotifier.value = List<EsportCenter>.unmodifiable(localCenters);
      return;
    }

    try {
      final remoteCenters = await _loadRemoteCenters();
      final merged = _mergeCenters(
        localCenters: localCenters,
        remoteCenters: remoteCenters,
      );

      await _persistLocal(merged);
      centersNotifier.value = List<EsportCenter>.unmodifiable(merged);
      await _syncMergedCentersToCloud(
        merged: merged,
        remoteCenters: remoteCenters,
      );
      _startCloudSync();
    } catch (error, stackTrace) {
      debugPrint('CenterStore.initialize cloud sync failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      centersNotifier.value = List<EsportCenter>.unmodifiable(localCenters);
    }
  }

  static List<EsportCenter> all() => centersNotifier.value;

  static List<EsportCenter> ownedBy(String? ownerEmail) {
    final normalizedOwnerEmail = _normalizeOwnerEmail(ownerEmail);
    if (normalizedOwnerEmail == null) return const <EsportCenter>[];
    return centersNotifier.value
        .where(
          (center) => _normalizeOwnerEmail(center.ownerEmail) == normalizedOwnerEmail,
        )
        .toList(growable: false);
  }

  static Future<void> addCenter(EsportCenter center) async {
    final next = [...centersNotifier.value, center];
    await _save(next);
  }

  static Future<void> updateCenter(EsportCenter center) async {
    final next = centersNotifier.value
        .map((item) => item.id == center.id ? center : item)
        .toList(growable: false);
    await _save(next);
  }

  static Future<void> deleteCenter(String centerId) async {
    final next = centersNotifier.value
        .where((item) => item.id != centerId)
        .toList(growable: false);
    await _save(next, deletedCenterIds: <String>{centerId});
  }

  static Future<void> deleteCenters(Set<String> centerIds) async {
    if (centerIds.isEmpty) return;
    final next = centersNotifier.value
        .where((item) => !centerIds.contains(item.id))
        .toList(growable: false);
    await _save(next, deletedCenterIds: centerIds);
  }

  static Future<List<EsportCenter>> _loadLocalCenters() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_centersKey);
    if (raw == null || raw.isEmpty) {
      await _persistLocal(seedCenters);
      return seedCenters;
    }

    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        await _persistLocal(seedCenters);
        return seedCenters;
      }

      final loaded = decoded
          .whereType<Map>()
          .map((e) => EsportCenter.fromMap(Map<String, dynamic>.from(e)))
          .where((center) => center.id.isNotEmpty)
          .toList(growable: false);
      final migrated = _sanitizeCenters(loaded);
      if (migrated.isEmpty) {
        await _persistLocal(seedCenters);
        return seedCenters;
      }
      if (!_sameCenterSet(migrated, loaded)) {
        await _persistLocal(migrated);
      }
      return migrated;
    } catch (_) {
      await _persistLocal(seedCenters);
      return seedCenters;
    }
  }

  static Future<List<EsportCenter>> _loadRemoteCenters() async {
    final snapshot = await _collection.get();
    final loaded = snapshot.docs
        .map((doc) {
          final data = Map<String, dynamic>.from(doc.data());
          data['id'] = data['id']?.toString().isNotEmpty == true ? data['id'] : doc.id;
          return EsportCenter.fromMap(data);
        })
        .where((center) => center.id.isNotEmpty)
        .toList(growable: false);
    return _sanitizeCenters(loaded);
  }

  static void _startCloudSync() {
    _cloudSubscription?.cancel();
    _cloudSubscription = _collection.snapshots().listen((snapshot) async {
      final remoteCenters = _sanitizeCenters(
        snapshot.docs
            .map((doc) {
              final data = Map<String, dynamic>.from(doc.data());
              data['id'] =
                  data['id']?.toString().isNotEmpty == true ? data['id'] : doc.id;
              return EsportCenter.fromMap(data);
            })
            .toList(growable: false),
      );

      if (remoteCenters.isEmpty) return;
      final merged = _mergeCenters(
        localCenters: centersNotifier.value,
        remoteCenters: remoteCenters,
      );
      await _persistLocal(merged);
      centersNotifier.value = List<EsportCenter>.unmodifiable(merged);
    });
  }

  static Future<void> _save(
    List<EsportCenter> centers, {
    Set<String> deletedCenterIds = const <String>{},
  }) async {
    final sanitized = _sanitizeCenters(centers);
    await _persistLocal(sanitized);
    centersNotifier.value = List<EsportCenter>.unmodifiable(sanitized);

    if (!firebaseAvailable) return;

    try {
      final batch = FirebaseFirestore.instance.batch();
      for (final center in sanitized) {
        batch.set(_collection.doc(center.id), _cloudMapFor(center));
      }
      for (final centerId in deletedCenterIds) {
        batch.delete(_collection.doc(centerId));
      }
      await batch.commit();
    } catch (error, stackTrace) {
      debugPrint('CenterStore._save cloud sync failed: $error');
      debugPrintStack(stackTrace: stackTrace);
    }
  }

  static Future<void> _persistLocal(List<EsportCenter> centers) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _centersKey,
      jsonEncode(centers.map((e) => e.toMap()).toList()),
    );
  }

  static Future<void> _syncMergedCentersToCloud({
    required List<EsportCenter> merged,
    required List<EsportCenter> remoteCenters,
  }) async {
    if (_sameCenterSet(merged, remoteCenters)) return;

    final remoteIds = remoteCenters.map((e) => e.id).toSet();
    final mergedIds = merged.map((e) => e.id).toSet();
    final removedIds = remoteIds.difference(mergedIds);

    final batch = FirebaseFirestore.instance.batch();
    for (final center in merged) {
      batch.set(_collection.doc(center.id), _cloudMapFor(center));
    }
    for (final centerId in removedIds) {
      batch.delete(_collection.doc(centerId));
    }
    await batch.commit();
  }

  static List<EsportCenter> _mergeCenters({
    required List<EsportCenter> localCenters,
    required List<EsportCenter> remoteCenters,
  }) {
    final merged = <String, EsportCenter>{
      for (final center in remoteCenters) center.id: center,
    };

    for (final center in localCenters) {
      final existing = merged[center.id];
      merged[center.id] = existing == null
          ? center
          : _preferLocalIfLikelyUserData(local: center, remote: existing);
    }

    return merged.values.toList(growable: false)
      ..sort((a, b) => a.name.compareTo(b.name));
  }

  static EsportCenter _preferLocalIfLikelyUserData({
    required EsportCenter local,
    required EsportCenter remote,
  }) {
    final mergedMedia = remote.copyWith(
      profileImageBase64: local.profileImageBase64 ?? remote.profileImageBase64,
      imagesBase64: local.imagesBase64.isNotEmpty ? local.imagesBase64 : remote.imagesBase64,
    );
    final localLooksCustom = local.ownerEmail != null && local.ownerEmail!.isNotEmpty;
    final remoteLooksSeed = seedCenters.any((seed) => seed.id == remote.id);
    if (localLooksCustom && remoteLooksSeed) {
      return local;
    }
    return mergedMedia;
  }

  static List<EsportCenter> _sanitizeCenters(List<EsportCenter> centers) {
    final migrated = centers
        .map(_mergeSeedMetadataIfNeeded)
        .where((center) => !_isRemovedLegacyCenter(center))
        .where((center) => center.id.isNotEmpty)
        .toList(growable: false);
    if (migrated.isEmpty) {
      return List<EsportCenter>.unmodifiable(seedCenters);
    }
    return migrated;
  }

  static bool _isRemovedLegacyCenter(EsportCenter center) {
    final normalizedName = center.name.toLowerCase().replaceAll(' ', '');
    final normalizedId = center.id.toLowerCase().replaceAll(' ', '');
    final hasOwner = center.ownerEmail != null && center.ownerEmail!.isNotEmpty;
    if (hasOwner) return false;
    return normalizedName == 'uniongaming' && normalizedId == 'uniongaming';
  }

  static String? _normalizeOwnerEmail(String? value) {
    final normalized = value?.trim().toLowerCase();
    if (normalized == null || normalized.isEmpty) {
      return null;
    }
    return normalized;
  }

  static EsportCenter _mergeSeedMetadataIfNeeded(EsportCenter center) {
    final seed = seedCenters.cast<EsportCenter?>().firstWhere(
          (item) => item?.id == center.id,
          orElse: () => null,
        );
    if (seed == null) return center;

    final hasDefaultRating = center.rating == 4.7;
    final hasDefaultReviewCount = center.reviewCount == 24;
    final hasDefaultSnippet =
        center.reviewSnippet == 'Players like the setup and atmosphere.';

    if (!hasDefaultRating && !hasDefaultReviewCount && !hasDefaultSnippet) {
      return center;
    }

    return center.copyWith(
      rating: hasDefaultRating ? seed.rating : center.rating,
      reviewCount: hasDefaultReviewCount ? seed.reviewCount : center.reviewCount,
      reviewSnippet:
          hasDefaultSnippet ? seed.reviewSnippet : center.reviewSnippet,
    );
  }

  static bool _sameCenterSet(List<EsportCenter> a, List<EsportCenter> b) {
    if (a.length != b.length) return false;
    final encodedA = (a.map((e) => e.toMap()).toList()..sort(_compareMaps))
        .map(jsonEncode)
        .toList(growable: false);
    final encodedB = (b.map((e) => e.toMap()).toList()..sort(_compareMaps))
        .map(jsonEncode)
        .toList(growable: false);
    return listEquals(encodedA, encodedB);
  }

  static int _compareMaps(Map<String, dynamic> a, Map<String, dynamic> b) {
    return (a['id']?.toString() ?? '').compareTo(b['id']?.toString() ?? '');
  }

  static Map<String, dynamic> _cloudMapFor(EsportCenter center) {
    final data = Map<String, dynamic>.from(center.toMap());
    data.remove('profileImageBase64');
    data.remove('imagesBase64');
    return data;
  }

  static CollectionReference<Map<String, dynamic>> get _collection =>
      FirebaseFirestore.instance.collection(_collectionName);
}
