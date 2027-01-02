import 'dart:async';
import 'dart:io';
import 'package:image_picker/image_picker.dart';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter_svga_easyplayer/flutter_svga_easyplayer.dart';
import 'package:video_player/video_player.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:ffmpeg_kit_flutter_new_full/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_full/return_code.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// In-app square crop editor shared by registration, profile DP and room DP.
/// This avoids launching the native cropper activity, which was closing the app
/// on some Android devices. Cancel returns null and leaves the previous DP intact.
Future<XFile?> _cropMindoDpSquare(BuildContext context, XFile image) async {
  final boundaryKey = GlobalKey();
  const cropSize = 280.0;

  return showDialog<XFile?>(
    context: context,
    barrierDismissible: false,
    builder: (dialogContext) {
      bool saving = false;

      return StatefulBuilder(
        builder: (context, setDialogState) {
          Future<void> confirmCrop() async {
            if (saving) return;
            setDialogState(() => saving = true);
            try {
              await WidgetsBinding.instance.endOfFrame;
              final renderObject =
                  boundaryKey.currentContext?.findRenderObject();
              if (renderObject is! RenderRepaintBoundary) {
                throw StateError('Crop preview is not ready.');
              }
              final ui.Image cropped = await renderObject.toImage(
                pixelRatio: 2,
              );
              final byteData = await cropped.toByteData(
                format: ui.ImageByteFormat.png,
              );
              cropped.dispose();
              if (byteData == null) {
                throw StateError('Unable to export cropped image.');
              }

              final output = File(
                '${Directory.systemTemp.path}/mindo_dp_${DateTime.now().microsecondsSinceEpoch}.png',
              );
              await output.writeAsBytes(
                byteData.buffer.asUint8List(),
                flush: true,
              );
              if (dialogContext.mounted) {
                Navigator.of(dialogContext).pop(XFile(output.path));
              }
            } catch (e, stack) {
              debugPrint('MINDO in-app DP crop failed: $e');
              debugPrintStack(stackTrace: stack);
              if (dialogContext.mounted) {
                setDialogState(() => saving = false);
                ScaffoldMessenger.of(dialogContext).showSnackBar(
                  const SnackBar(
                    content: Text('Unable to crop this image. Please try another photo.'),
                  ),
                );
              }
            }
          }

          return AlertDialog(
            backgroundColor: const Color(0xFF171225),
            title: const Text(
              'Adjust Square DP',
              style: TextStyle(color: Colors.white),
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text(
                  'Pinch to zoom and drag to position your photo.',
                  style: TextStyle(color: Colors.white70, fontSize: 12),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 14),
                Center(
                  child: ClipRect(
                    child: RepaintBoundary(
                      key: boundaryKey,
                      child: SizedBox(
                        width: cropSize,
                        height: cropSize,
                        child: ClipRect(
                          child: InteractiveViewer(
                            minScale: 1,
                            maxScale: 4,
                            boundaryMargin: const EdgeInsets.all(100),
                            child: Image.file(
                              File(image.path),
                              width: cropSize,
                              height: cropSize,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => const ColoredBox(
                                color: Colors.black,
                                child: Center(
                                  child: Icon(Icons.broken_image,
                                      color: Colors.white),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: saving
                    ? null
                    : () => Navigator.of(dialogContext).pop(null),
                child: const Text('Cancel'),
              ),
              ElevatedButton(
                onPressed: saving ? null : confirmCrop,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFFFC857),
                  foregroundColor: Colors.black,
                ),
                child: Text(saving ? 'Saving...' : 'Use Photo'),
              ),
            ],
          );
        },
      );
    },
  );
}

const String apiBaseUrl =
    'https://mindo-voice-chat-server.onrender.com';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await LiveKitClient.initialize();
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.light,
      statusBarBrightness: Brightness.dark,
      systemNavigationBarColor: Colors.transparent,
      systemNavigationBarIconBrightness: Brightness.light,
    ),
  );
  runApp(const VoiceChatApp());
}

/// Required permissions are requested on Login/Create Account only.
/// Login/registration cannot continue until camera, photos, music/audio and
/// microphone permissions are granted. Location and notifications are optional.
Future<bool> _requestMindoAccountPermissions(BuildContext context) async {
  final requiredPermissions = <Permission>[
    Permission.camera,
    Permission.photos,
    if (Platform.isAndroid) Permission.audio else Permission.mediaLibrary,
    Permission.microphone,
  ];

  final optionalPermissions = <Permission>[
    Permission.locationWhenInUse,
    Permission.notification,
  ];

  Future<bool> requestRequired() async {
    for (final permission in requiredPermissions) {
      PermissionStatus status;
      try {
        status = await permission.request();
      } catch (e) {
        debugPrint('MINDO required permission request failed for $permission: $e');
        status = await permission.status;
      }

      // Android 13+ uses READ_MEDIA_AUDIO / READ_MEDIA_IMAGES. Older
      // Android releases use READ_EXTERNAL_STORAGE for local media access.
      if ((permission == Permission.audio || permission == Permission.photos) &&
          Platform.isAndroid &&
          !status.isGranted &&
          !(permission == Permission.photos && status.isLimited)) {
        try {
          final legacyAudioStatus = await Permission.storage.request();
          debugPrint('MINDO legacy music permission: $legacyAudioStatus');
          if (legacyAudioStatus.isGranted) continue;
        } catch (e) {
          debugPrint('MINDO legacy music permission request failed: $e');
        }
      }

      debugPrint('MINDO required permission $permission: $status');
      if (!status.isGranted && !(permission == Permission.photos && status.isLimited)) {
        if (!context.mounted) return false;
        final openSettings = status.isPermanentlyDenied || status.isRestricted;
        final choice = await showDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => AlertDialog(
            title: const Text('Required permission'),
            content: Text(
              '${permission.toString().split('.').last} permission is required to use MINDO. '
              'Please allow it to continue.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, false),
                child: const Text('Cancel'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialogContext, true),
                child: Text(openSettings ? 'Open Settings' : 'Try Again'),
              ),
            ],
          ),
        );

        if (choice != true) return false;
        if (openSettings) {
          await openAppSettings();
          return false; // User must return and tap Login/Register again.
        }
        // Retry this required permission once; the outer auth action can be
        // tapped again if Android still reports it denied.
        try {
          status = await permission.request();
        } catch (_) {
          status = await permission.status;
        }
        if (!status.isGranted && !(permission == Permission.photos && status.isLimited)) {
          return false;
        }
      }
    }
    return true;
  }

  final requiredGranted = await requestRequired();
  if (!requiredGranted || !context.mounted) return false;

  // Optional permissions never block login or account creation.
  for (final permission in optionalPermissions) {
    try {
      final status = await permission.request();
      debugPrint('MINDO optional permission $permission: $status');
    } catch (e) {
      debugPrint('MINDO optional permission request failed for $permission: $e');
    }
  }
  return true;
}

class VoiceChatApp extends StatelessWidget {
  const VoiceChatApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'MINDO VOICE CHAT',
      debugShowCheckedModeBanner: false,
      builder: (context, child) => AnnotatedRegion<SystemUiOverlayStyle>(
        value: const SystemUiOverlayStyle(
          statusBarColor: Colors.transparent,
          statusBarIconBrightness: Brightness.light,
          statusBarBrightness: Brightness.dark,
          systemNavigationBarColor: Colors.transparent,
          systemNavigationBarIconBrightness: Brightness.light,
        ),
        child: child ?? const SizedBox.shrink(),
      ),
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: Colors.deepPurple,
        scaffoldBackgroundColor: const Color(0xFFF7F5FA),
        splashFactory: NoSplash.splashFactory,
        splashColor: Colors.transparent,
        highlightColor: Colors.transparent,
        hoverColor: Colors.transparent,
        focusColor: Colors.transparent,
      ),
      home: const AuthGate(),
    );
  }
}

// ============================================================
// API SERVICE
// ============================================================

class ApiService {
  Future<Map<String, dynamic>> login(
    String email,
    String password,
  ) async {
    final response = await http.post(
      Uri.parse(
        '$apiBaseUrl/api/auth/login',
      ),
      headers: {
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'username': email,
        'password': password,
      }),
    );

    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> register(
    String name,
    String email,
    String password,
  ) async {
    final response = await http.post(
      Uri.parse(
        '$apiBaseUrl/api/auth/register',
      ),
      headers: {
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'username': email,
        'password': password,
      }),
    );

    return _handleResponse(response);
  }

  Future<List<Map<String, dynamic>>> getRoomThemes(String token, {required bool mine}) async {
    final response = await http.get(Uri.parse('$apiBaseUrl${mine ? '/api/themes/mine' : '/api/themes/mindo'}'), headers: {'Authorization': 'Bearer $token'});
    final rows = _handleResponse(response)['themes'];
    return rows is List ? rows.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList() : <Map<String, dynamic>>[];
  }

  Future<Map<String, dynamic>> uploadRoomTheme(String token, File file, {required int validityDays, String title = 'My Theme'}) async {
    final ext = file.path.toLowerCase().split('.').last;
    final mime = switch (ext) { 'png' => 'image/png', 'jpg' || 'jpeg' => 'image/jpeg', 'webp' => 'image/webp', _ => throw Exception('Only PNG, JPG and WEBP images are supported') };
    final bytes = await file.readAsBytes();
    if (bytes.isEmpty) throw Exception('Selected image is empty');
    if (bytes.length > 12 * 1024 * 1024) throw Exception('Theme image must be 12 MB or smaller');
    final uri = Uri.parse('$apiBaseUrl/api/themes/upload').replace(queryParameters: {'title': title, 'validity_days': '$validityDays'});
    final response = await http.post(uri, headers: {'Authorization': 'Bearer $token', 'Content-Type': mime}, body: bytes);
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>?> getSelectedRoomTheme(String token) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/themes/selected'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response)['theme'] as Map<String, dynamic>?;
  }

  Future<Map<String, dynamic>> applyRoomTheme(String token, String themeId) async {
    final response = await http.put(Uri.parse('$apiBaseUrl/api/themes/apply/$themeId'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomThemePricing(String token) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/themes/pricing'), headers: {'Authorization': 'Bearer $token'});
    return Map<String, dynamic>.from(_handleResponse(response)['pricing'] ?? {});
  }

  Future<Map<String, dynamic>> purchaseRoomTheme(String token, String themeId, {required int validityDays, required String idempotencyKey}) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/themes/purchase/$themeId'),
      headers: {'Authorization': 'Bearer $token', 'Content-Type': 'application/json'},
      body: jsonEncode({'validity_days': validityDays, 'idempotency_key': idempotencyKey}),
    );
    return _handleResponse(response);
  }

  Future<List<dynamic>> getRooms(
    String token,
  ) async {
    final response = await http.get(
      Uri.parse(
        '$apiBaseUrl/api/rooms',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    final data = _handleResponse(response);

    return data['rooms'] ?? [];
  }

  Future<Map<String, dynamic>?> getMyRoom(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/me/rooms'),
      headers: {'Authorization': 'Bearer $token'},
    );
    final data = _handleResponse(response);
    final room = data['room'];
    return room is Map ? Map<String, dynamic>.from(room) : null;
  }

  Future<List<dynamic>> getFollowedRooms(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/me/room-follows'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return (_handleResponse(response)['rooms'] as List?) ?? [];
  }

  Future<List<dynamic>> getLatestRooms(String token) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/me/room-latest'), headers: {'Authorization': 'Bearer $token'});
    return (_handleResponse(response)['rooms'] as List?) ?? [];
  }

  Future<bool> toggleRoomFollow(String token, String roomId) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/follow'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response)['following'] == true;
  }

  Future<void> recordRoomVisit(String token, String roomId) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/visit'), headers: {'Authorization': 'Bearer $token'});
    _handleResponse(response);
  }

Future<Map<String, dynamic>> createRoom(
  String token,
  String name, {
  String? coverImageUrl,
}) async {
  final response = await http.post(
    Uri.parse('$apiBaseUrl/api/rooms'),
    headers: {
      'Content-Type': 'application/json',
      'Authorization': 'Bearer $token',
    },
    body: jsonEncode({
      'name': name,
      'cover_image_url': coverImageUrl,
    }),
  );

  return _handleResponse(response);
}
    
  Future<Map<String, dynamic>> me(
    String token,
  ) async {
    final response = await http.get(
      Uri.parse(
        '$apiBaseUrl/api/me',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    return _handleResponse(response);
  }

  // ==========================================================
  // SAVE PROFILE DETAILS
  // ==========================================================

  Future<Map<String, dynamic>> saveProfileDetails(
    String token,
    String displayName,
    String signature,
    String birthday, {
    String? country,
    String? gender,
  }) async {
    final response = await http.put(
      Uri.parse(
        '$apiBaseUrl/api/me/profile',
      ),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: jsonEncode({
        'display_name':
            displayName.trim(),
        'signature':
            signature.trim(),
        'birthday':
            birthday.trim().isEmpty
                ? null
                : birthday.trim(),
        'country':
            country?.trim().isEmpty ?? true
                ? null
                : country!.trim(),
        'gender':
            gender?.trim().isEmpty ?? true
                ? null
                : gender!.trim(),
      }),
    );

    return _handleResponse(response);
  }

  // ==========================================================
  // SAVE PROFILE PHOTO
  // ==========================================================

  Future<Map<String, dynamic>> saveProfilePhoto(
    String token,
    String avatarUrl,
  ) async {
    final response = await http.put(
      Uri.parse(
        '$apiBaseUrl/api/me/avatar',
      ),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: jsonEncode({
        'avatar_url': avatarUrl,
      }),
    );

    return _handleResponse(response);
  }

  // ==========================================================
  // ROOM SEATS
  // ==========================================================

  Future<Map<String, dynamic>> getRoomMembers(
    String token,
    String roomId,
  ) async {
    final response = await http.get(
      Uri.parse(
        '$apiBaseUrl/api/rooms/$roomId/members',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> sendRoomReaction(String token, String roomId, String emoji) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/reactions'),
      headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
      body: jsonEncode({'emoji': emoji}));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomReactions(String token, String roomId, int afterId) async {
    final uri = Uri.parse('$apiBaseUrl/api/rooms/$roomId/reactions').replace(queryParameters: {'afterId': '$afterId'});
    final response = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> createSeatRequest(String token, String roomId, int seatNumber) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/seat-requests'),
      headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
      body: jsonEncode({'seatNumber': seatNumber}));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getSeatRequests(String token, String roomId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/rooms/$roomId/seat-requests'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> decideSeatRequest(String token, String roomId, String requestId, bool approve) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/seat-requests/$requestId/decision'),
      headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
      body: jsonEncode({'approve': approve}));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getGlobalRoomRanking(
    String token,
    String period,
  ) async {
    final uri = Uri.parse('$apiBaseUrl/api/rankings/rooms')
        .replace(queryParameters: {'period': period});
    final response = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getGlobalAgencyRanking(
    String token,
    String period,
  ) async {
    final uri = Uri.parse('$apiBaseUrl/api/rankings/agencies')
        .replace(queryParameters: {'period': period});
    final response = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getGlobalUserRanking(
    String token,
    String category,
    String period,
  ) async {
    final uri = Uri.parse('$apiBaseUrl/api/rankings/users').replace(
      queryParameters: {'category': category, 'period': period},
    );
    final response = await http.get(
      uri,
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomRanking(
    String token,
    String roomId,
    String category,
    String period,
  ) async {
    final uri = Uri.parse('$apiBaseUrl/api/rooms/$roomId/rankings')
        .replace(queryParameters: {'category': category, 'period': period});
    final response = await http.get(uri, headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> roomModerationAction(
    String token,
    String roomId,
    Map<String, dynamic> payload,
  ) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/moderation'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: jsonEncode(payload),
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> joinRoomSeat(
    String token,
    String roomId,
    int seatNumber,
  ) async {
    final response = await http.post(
      Uri.parse(
        '$apiBaseUrl/api/rooms/$roomId/seats/$seatNumber/join',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> leaveRoomSeat(
    String token,
    String roomId,
    int seatNumber,
  ) async {
    final response = await http.post(
      Uri.parse(
        '$apiBaseUrl/api/rooms/$roomId/seats/$seatNumber/leave',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> leaveRoom(
    String token,
    String roomId,
  ) async {
    final response = await http.post(
      Uri.parse(
        '$apiBaseUrl/api/rooms/$roomId/leave',
      ),
      headers: {
        'Authorization': 'Bearer $token',
      },
    );

    return _handleResponse(response);
  }

  // PUBLIC PROFILE: profile, room tracking, follow and private chat
  Future<Map<String, dynamic>> getPublicProfile(String userId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/users/$userId/profile'));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> heartbeatGlobalPresence(String token) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/presence/heartbeat'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> endGlobalPresence(String token) async {
    final response = await http.delete(
      Uri.parse('$apiBaseUrl/api/presence'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> startRoomPresence(String token, String roomId) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/presence'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> heartbeatRoomPresence(String token, String roomId) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/presence/heartbeat'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> endRoomPresence(String token, String roomId) async {
    final response = await http.delete(Uri.parse('$apiBaseUrl/api/rooms/$roomId/presence'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getTrackedRoom(String token, String userId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/users/$userId/track-room'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> toggleFollow(String token, String userId) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/users/$userId/follow'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getFollowStatus(String token, String userId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/users/$userId/follow-status'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getChatMessages(String token, String userId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/chat/$userId/messages'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> sendChatMessage(String token, String userId, String body) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/chat/$userId/messages'), headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'}, body: jsonEncode({'body': body}));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomSystemNotice(String token, String roomId) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/system-notice'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomChatMessages(String token, String roomId) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/rooms/$roomId/chat/messages'),
        headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getMyChatBubble(String token) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/me/chat-bubble'),
        headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> sendRoomChatMessage(String token, String roomId, String body) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/rooms/$roomId/chat/messages'),
        headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'},
        body: jsonEncode({'body': body}));
    return _handleResponse(response);
  }

    
  // ROOM GIFTS: catalogue and secure server-side sending.
  Future<List<dynamic>> getGiftCatalog(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/gifts/catalog'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response)['gifts'] ?? [];
  }

  Future<Map<String, dynamic>> getRoomDailyCoins(String token, String roomId) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/daily-coins'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomGiftEvents(String token, String roomId) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/gifts/events'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getRoomEntryEvents(String token, String roomId, int sinceMillis, String sessionEntryId) async {
    final uri = Uri.parse('$apiBaseUrl/api/rooms/$roomId/entry-events')
        .replace(queryParameters: {
          'since': sinceMillis.toString(),
          'sessionEntryId': sessionEntryId,
        });
    final response = await http.get(
      uri,
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> sendRoomGift(
    String token, {
    required String giftId,
    required String roomId,
    required List<String> receiverUids,
    required int quantity,
    required String idempotencyKey,
  }) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/gifts/send'),
      headers: {
        'Content-Type': 'application/json',
        'Authorization': 'Bearer $token',
      },
      body: jsonEncode({
        'gift_id': giftId,
        'room_id': roomId,
        'receiver_uids': receiverUids,
        'quantity': quantity,
        'idempotency_key': idempotencyKey,
      }),
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getDiamondExchange(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/wallet/diamonds'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getCoinHistory(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/wallet/coin-history'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> exchangeDiamonds(String token, int diamonds) async {
    final response = await http.post(Uri.parse('$apiBaseUrl/api/wallet/diamonds/exchange'), headers: {'Content-Type': 'application/json', 'Authorization': 'Bearer $token'}, body: jsonEncode({'diamonds': diamonds}));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getDiamondHistory(String token) async {
    final response = await http.get(Uri.parse('$apiBaseUrl/api/wallet/diamond-history'), headers: {'Authorization': 'Bearer $token'});
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getLevelProgress(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/levels/me'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getLevelConfig(String token) async {
    final response = await http.get(
      Uri.parse('$apiBaseUrl/api/levels/config'),
      headers: {'Authorization': 'Bearer $token'},
    );
    return _handleResponse(response);
  }

  Map<String, dynamic> _handleResponse(
    http.Response response,
  ) {
    dynamic body;

    try {
      body = jsonDecode(response.body);
    } catch (_) {
      body = {};
    }

    if (response.statusCode >= 200 &&
        response.statusCode < 300) {
      if (body is Map<String, dynamic>) {
        return body;
      }

      return {};
    }

    String message =
        'Something went wrong';

    if (body is Map &&
        body['message'] != null) {
      message =
          body['message'].toString();
    } else if (body is Map &&
        body['error'] != null) {
      message =
          body['error'].toString();
    }

    throw Exception(message);
  }
  Future<Map<String, dynamic>> startRoomMusicIngress(
    String token,
    String roomId,
    String trackTitle,
  ) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/music/start'),
      headers: {
        'Authorization': 'Bearer $token',
        'Content-Type': 'application/json',
      },
      body: jsonEncode({'trackTitle': trackTitle}),
    ).timeout(const Duration(seconds: 25));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> stopRoomMusicIngress(
    String token,
    String roomId,
  ) async {
    final response = await http.post(
      Uri.parse('$apiBaseUrl/api/rooms/$roomId/music/stop'),
      headers: {'Authorization': 'Bearer $token'},
    ).timeout(const Duration(seconds: 20));
    return _handleResponse(response);
  }

  Future<Map<String, dynamic>> getLiveKitToken(String token, String roomId) async {
    final response = await http
        .post(
          Uri.parse('$apiBaseUrl/api/rooms/$roomId/livekit-token'),
          headers: {'Authorization': 'Bearer $token'},
        )
        .timeout(const Duration(seconds: 15));
    return _handleResponse(response);
  }
}

final ApiService api = ApiService();

// ============================================================
// MINDO ROOM MUSIC PLAYER — device-local playlist + direct RTMP broadcast
// Playlist files stay inside app documents storage. Only encoded live audio
// is sent to LiveKit Ingress; no MP3 file is uploaded or retained on server.
// ============================================================

class _MindoLocalTrack {
  const _MindoLocalTrack({required this.title, required this.path});
  final String title;
  final String path;

  Map<String, dynamic> toJson() => {'title': title, 'path': path};
  factory _MindoLocalTrack.fromJson(Map<String, dynamic> json) =>
      _MindoLocalTrack(
        title: (json['title'] ?? 'Unknown track').toString(),
        path: (json['path'] ?? '').toString(),
      );
}

class MindoMusicPlayerScreen extends StatefulWidget {
  const MindoMusicPlayerScreen({
    super.key,
    required this.token,
    required this.roomId,
    required this.roomName,
  });

  final String token;
  final String roomId;
  final String roomName;

  @override
  State<MindoMusicPlayerScreen> createState() => _MindoMusicPlayerScreenState();
}

class _MindoMusicPlayerScreenState extends State<MindoMusicPlayerScreen>
    with SingleTickerProviderStateMixin {
  static const _playlistKey = 'mindo_local_mp3_playlist_v1';
  static const _gold = Color(0xFFE8C46A);
  static const _panel = Color(0xFF211638);

  final AudioPlayer _player = AudioPlayer();
  final List<_MindoLocalTrack> _tracks = [];
  late final AnimationController _discController;
  StreamSubscription<Duration>? _positionSubscription;
  StreamSubscription<void>? _completeSubscription;

  int _selectedIndex = -1;
  Duration _position = Duration.zero;
  Duration _duration = Duration.zero;
  bool _playing = false;
  bool _busy = false;
  bool _shuffle = false;
  bool _repeat = false;
  double _volume = 0.85;
  String? _rtmpPublishUrl;
  int? _djSlot;
  int? _ffmpegSessionId;
  int _playGeneration = 0;
  bool _minimized = false;
  Offset _miniPosition = const Offset(0, 180);

  @override
  void initState() {
    super.initState();
    _discController = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    );
    _positionSubscription = _player.onPositionChanged.listen((value) {
      if (mounted) setState(() => _position = value);
    });
    _player.onDurationChanged.listen((value) {
      if (mounted) setState(() => _duration = value);
    });
    // The FFmpeg RTMP publisher is the authoritative playback clock for the
    // room. Do not advance from the muted local monitor's completion event;
    // that event can race the network publisher and cause duplicate/early
    // track transitions.
    _loadPlaylist();
  }

  Future<void> _loadPlaylist() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_playlistKey);
    if (raw != null) {
      try {
        final decoded = jsonDecode(raw) as List;
        _tracks
          ..clear()
          ..addAll(decoded.whereType<Map>().map((e) =>
              _MindoLocalTrack.fromJson(Map<String, dynamic>.from(e))));
      } catch (e) {
        debugPrint('MINDO playlist metadata could not be read: $e');
      }
    }
    // Remove only stale playlist references; never delete files on logout.
    _tracks.removeWhere((track) => !File(track.path).existsSync());
    await _savePlaylist();
    if (mounted) setState(() {});
  }

  Future<void> _savePlaylist() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _playlistKey,
      jsonEncode(_tracks.map((track) => track.toJson()).toList()),
    );
  }

  Future<void> _addMp3() async {
    if (_busy) return;
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['mp3'],
        allowMultiple: true,
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final docs = await getApplicationDocumentsDirectory();
      final musicDir = Directory('${docs.path}/MINDO_Music');
      await musicDir.create(recursive: true);
      int added = 0;
      for (final picked in result.files) {
        final safeName = picked.name.replaceAll(RegExp(r'[^A-Za-z0-9._ -]'), '_');
        final target = File(
          '${musicDir.path}/${DateTime.now().microsecondsSinceEpoch}_${safeName}',
        );
        if (picked.path != null && await File(picked.path!).exists()) {
          await File(picked.path!).copy(target.path);
        } else if (picked.bytes != null) {
          await target.writeAsBytes(picked.bytes!, flush: true);
        } else {
          continue;
        }
        _tracks.add(_MindoLocalTrack(
          title: picked.name.replaceAll(RegExp(r'\.mp3$', caseSensitive: false), ''),
          path: target.path,
        ));
        added++;
      }
      await _savePlaylist();
      if (mounted) {
        setState(() {});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(added == 0 ? 'No MP3 files were added.' : '$added MP3 added to your device playlist.')),
        );
      }
    } catch (e) {
      _showError('Could not add MP3: $e');
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: const Color(0xFF8E263B)),
    );
  }

  String _quote(String value) => "'${value.replaceAll("'", "'\\''")}'";

  Future<void> _ensureIngress() async {
    if (_rtmpPublishUrl != null) return;
    final info = await api.startRoomMusicIngress(
      widget.token,
      widget.roomId,
      _selectedIndex >= 0 ? _tracks[_selectedIndex].title : 'MINDO DJ',
    );
    final url = (info['url'] ?? '').toString().trim();
    final key = (info['streamKey'] ?? '').toString().trim();
    if (url.isEmpty || key.isEmpty) {
      throw Exception('Server did not return an RTMP publishing URL.');
    }
    _rtmpPublishUrl = '${url.replaceAll(RegExp(r'/+$'), '')}/$key';
    _djSlot = int.tryParse((info['slot'] ?? '').toString());
  }

  Future<void> _startRtmpAt(Duration offset) async {
    await _ensureIngress();
    final track = _tracks[_selectedIndex];
    final seconds = (offset.inMilliseconds / 1000).toStringAsFixed(3);
    final command = '-hide_banner -loglevel error -fflags +genpts '
        '-thread_queue_size 512 -re -ss $seconds '
        '-i ${_quote(track.path)} -vn -af volume=${_volume.toStringAsFixed(2)} '
        '-c:a aac -b:a 128k -ar 48000 -ac 2 '
        '-flush_packets 1 -max_delay 0 -f flv ${_quote(_rtmpPublishUrl!)}';
    final generation = ++_playGeneration;
    final session = await FFmpegKit.executeAsync(command, (completed) async {
      final code = await completed.getReturnCode();
      if (!mounted || generation != _playGeneration) return;
      if (ReturnCode.isSuccess(code) && _playing) {
        debugPrint('MINDO DJ RTMP source completed.');
        if (_repeat && _selectedIndex >= 0) {
          await _playSelected(_selectedIndex, startAt: Duration.zero);
        } else {
          await _playNext();
        }
      } else if (ReturnCode.isCancel(code)) {
        debugPrint('MINDO DJ RTMP stream paused/stopped.');
      } else if (!_busy && _playing) {
        final logs = await completed.getOutput();
        _showError('Music broadcast stopped${logs == null ? '.' : ': $logs'}');
        await _player.pause();
        if (mounted) setState(() => _playing = false);
        _discController.stop();
      }
    });
    _ffmpegSessionId = await session.getSessionId();
  }

  Future<void> _cancelRtmp() async {
    _playGeneration++;
    final id = _ffmpegSessionId;
    _ffmpegSessionId = null;
    if (id != null) await FFmpegKit.cancel(id);
  }

  Future<void> _playSelected(int index, {Duration startAt = Duration.zero}) async {
    if (_busy || index < 0 || index >= _tracks.length) return;
    setState(() => _busy = true);
    try {
      await _cancelRtmp();
      await _player.stop();
      _selectedIndex = index;
      _position = startAt;
      _duration = Duration.zero;
      // Avoid hearing the same DJ audio twice: the room-returned Ingress
      // track is the monitor; the local player is muted but drives position.
      await _player.setVolume(0.0);
      await _startRtmpAt(startAt);
      await _player.play(DeviceFileSource(_tracks[index].path), position: startAt);
      if (!mounted) return;
      setState(() => _playing = true);
      _discController.repeat();
    } catch (e) {
      _showError('DJ broadcast could not start: $e');
      await _cancelRtmp();
      if (_rtmpPublishUrl != null) {
        try { await api.stopRoomMusicIngress(widget.token, widget.roomId); } catch (_) {}
        _rtmpPublishUrl = null;
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _togglePlay() async {
    if (_busy) return;
    if (_selectedIndex < 0) {
      if (_tracks.isNotEmpty) await _playSelected(0);
      else await _addMp3();
      return;
    }
    if (_playing) {
      setState(() => _busy = true);
      try {
        _position = await _player.getCurrentPosition() ?? _position;
        await _cancelRtmp();
        await _player.pause();
        if (mounted) setState(() => _playing = false);
        _discController.stop();
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    } else {
      setState(() => _busy = true);
      try {
        _position = await _player.getCurrentPosition() ?? _position;
        await _startRtmpAt(_position);
        await _player.resume();
        if (mounted) setState(() => _playing = true);
        _discController.repeat();
      } catch (e) {
        _showError('Music could not resume: $e');
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    }
  }

  Future<void> _playNext() async {
    if (_tracks.isEmpty) return;
    final next = _shuffle && _tracks.length > 1
        ? (math.Random().nextInt(_tracks.length - 1) + (_selectedIndex + 1)) % _tracks.length
        : (_selectedIndex + 1) % _tracks.length;
    await _playSelected(next);
  }

  Future<void> _playPrevious() async {
    if (_position > const Duration(seconds: 3)) {
      await _playSelected(_selectedIndex, startAt: Duration.zero);
      return;
    }
    if (_tracks.isEmpty) return;
    await _playSelected((_selectedIndex - 1 + _tracks.length) % _tracks.length);
  }

  Future<void> _seek(Duration value) async {
    if (_selectedIndex < 0) return;
    final wasPlaying = _playing;
    if (wasPlaying) await _cancelRtmp();
    await _player.seek(value);
    _position = value;
    if (wasPlaying) {
      await _startRtmpAt(value);
    }
    if (mounted) setState(() {});
  }

  Future<void> _removeTrack(int index) async {
    if (index < 0 || index >= _tracks.length) return;
    if (index == _selectedIndex) await _stopDj();
    final track = _tracks.removeAt(index);
    try { await File(track.path).delete(); } catch (_) {}
    if (_selectedIndex > index) _selectedIndex--;
    if (_tracks.isEmpty) _selectedIndex = -1;
    await _savePlaylist();
    if (mounted) setState(() {});
  }

  Future<void> _stopDj() async {
    await _cancelRtmp();
    await _player.stop();
    if (_rtmpPublishUrl != null) {
      try { await api.stopRoomMusicIngress(widget.token, widget.roomId); }
      catch (e) { debugPrint('MINDO DJ slot release failed: $e'); }
    }
    _rtmpPublishUrl = null;
    _djSlot = null;
    _playing = false;
    _position = Duration.zero;
    _discController.stop();
    if (mounted) setState(() {});
  }

  String _time(Duration d) {
    final minutes = d.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  void dispose() {
    _playGeneration++;
    _positionSubscription?.cancel();
    _completeSubscription?.cancel();
    _discController.dispose();
    _cancelRtmp();
    _player.dispose();
    if (_rtmpPublishUrl != null) {
      api.stopRoomMusicIngress(widget.token, widget.roomId).catchError((e) {
        debugPrint('MINDO DJ cleanup failed: $e');
        return <String, dynamic>{};
      });
    }
    super.dispose();
  }

  void _minimizePlayer() {
    final size = MediaQuery.sizeOf(context);
    setState(() {
      _minimized = true;
      _miniPosition = Offset(
        (size.width - 86).clamp(8.0, (size.width - 70).clamp(8.0, double.infinity)).toDouble(),
        (MediaQuery.paddingOf(context).top + 110).clamp(8.0, (size.height - 102).clamp(8.0, double.infinity)).toDouble(),
      );
    });
  }

  void _restorePlayer() {
    if (mounted) setState(() => _minimized = false);
  }

  Widget _buildMiniDisc() {
    final media = MediaQuery.of(context);
    const discSize = 70.0;
    final maxLeft =
        (media.size.width - discSize - 18).clamp(0.0, double.infinity).toDouble();
    final maxTop =
        (media.size.height - discSize - media.padding.bottom - 18)
            .clamp(0.0, double.infinity)
            .toDouble();
    final safeMinTop = media.padding.top.clamp(0.0, maxTop).toDouble();

    return Positioned(
      left: _miniPosition.dx.clamp(0.0, maxLeft).toDouble(),
      top: _miniPosition.dy.clamp(safeMinTop, maxTop).toDouble(),
      width: discSize + 18,
      height: discSize + 18,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: 0,
            top: 0,
            width: discSize,
            height: discSize,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: _restorePlayer,
              onPanUpdate: (details) {
                setState(() {
                  _miniPosition = Offset(
                    (_miniPosition.dx + details.delta.dx)
                        .clamp(0.0, maxLeft)
                        .toDouble(),
                    (_miniPosition.dy + details.delta.dy)
                        .clamp(safeMinTop, maxTop)
                        .toDouble(),
                  );
                });
              },
              child: AnimatedBuilder(
                animation: _discController,
                builder: (context, discChild) {
                  final pulse = 0.94 + (_discController.value * 0.06);
                  return Stack(
                    alignment: Alignment.center,
                    children: [
                      if (_playing)
                        for (int ring = 0; ring < 3; ring++)
                          Container(
                            width: (discSize - 4 + ring * 8) * pulse,
                            height: (discSize - 4 + ring * 8) * pulse,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: const Color(0xFFFFC94A)
                                    .withOpacity(0.38 - ring * 0.09),
                                width: 1.4,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFFFFC94A)
                                      .withOpacity(0.12),
                                  blurRadius: 7 + ring * 3,
                                ),
                              ],
                            ),
                          ),
                      RotationTransition(
                        turns: _discController,
                        child: discChild,
                      ),
                    ],
                  );
                },
                child: Container(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const RadialGradient(
                      colors: [
                        Color(0xFF6B4B91),
                        Color(0xFF241832),
                        Color(0xFF09070E),
                      ],
                      stops: [0.12, 0.45, 1],
                    ),
                    border: Border.all(color: _gold, width: 2),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFB34CFF).withOpacity(0.65),
                        blurRadius: 22,
                        spreadRadius: 2,
                      ),
                      BoxShadow(color: _gold.withOpacity(0.25), blurRadius: 14),
                    ],
                  ),
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      for (int i = 0; i < 5; i++)
                        Container(
                          width: 54.0 - i * 7,
                          height: 54.0 - i * 7,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.white.withOpacity(0.10),
                            ),
                          ),
                        ),
                      Container(
                        width: 23,
                        height: 23,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: Color(0xFFE8C46A),
                        ),
                        child: const Icon(
                          Icons.music_note_rounded,
                          color: Color(0xFF211638),
                          size: 15,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: -2,
            top: -5,
            child: Material(
              color: const Color(0xFF211638),
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: () async {
                  await _stopDj();
                  if (mounted) Navigator.of(context).pop();
                },
                child: const Padding(
                  padding: EdgeInsets.all(3),
                  child: Icon(Icons.close_rounded, color: _gold, size: 16),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_minimized) {
      return SizedBox.expand(
        child: Stack(
          clipBehavior: Clip.none,
          children: [_buildMiniDisc()],
        ),
      );
    }
    final current = _selectedIndex >= 0 && _selectedIndex < _tracks.length
        ? _tracks[_selectedIndex]
        : null;
    final maxMs = math.max(1, _duration.inMilliseconds);
    final value = _position.inMilliseconds.clamp(0, maxMs).toDouble();
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && !_minimized) _minimizePlayer();
      },
      child: Scaffold(
      backgroundColor: const Color(0xFF100B1C),
      appBar: AppBar(
        backgroundColor: const Color(0xFF171025),
        foregroundColor: _gold,
        elevation: 0,
        title: const Text('MINDO MUSIC', style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1.4)),
        centerTitle: true,
        leading: IconButton(
          tooltip: 'Minimize music player',
          onPressed: _minimizePlayer,
          icon: const Icon(Icons.arrow_back_rounded, color: _gold),
        ),
        actions: [
          IconButton(
            tooltip: 'Minimize music player',
            onPressed: _minimizePlayer,
            icon: const Icon(Icons.remove_circle_outline_rounded, color: _gold),
          ),
          IconButton(
            tooltip: 'Add MP3',
            onPressed: _busy ? null : _addMp3,
            icon: const Icon(Icons.add_circle_outline_rounded, color: _gold),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 16, 18, 28),
          children: [
            Container(
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF39245E), Color(0xFF1A122B), Color(0xFF2B1A42)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(26),
                border: Border.all(color: _gold.withOpacity(0.55), width: 1.2),
                boxShadow: [BoxShadow(color: _gold.withOpacity(0.10), blurRadius: 24, spreadRadius: 1)],
              ),
              child: Column(
                children: [
                  Text(widget.roomName, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: _gold, fontSize: 13, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 18),
                  RotationTransition(
                    turns: _discController,
                    child: Container(
                      width: 184, height: 184,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: const RadialGradient(colors: [Color(0xFF6B4B91), Color(0xFF241832), Color(0xFF09070E)], stops: [0.12, 0.45, 1]),
                        border: Border.all(color: _gold, width: 2),
                        boxShadow: [BoxShadow(color: _gold.withOpacity(0.25), blurRadius: 24)],
                      ),
                      child: Stack(alignment: Alignment.center, children: [
                        for (int i = 0; i < 5; i++) Container(
                          width: 150.0 - i * 18, height: 150.0 - i * 18,
                          decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white.withOpacity(0.08))),
                        ),
                        Container(width: 54, height: 54, decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFE8C46A)),
                          child: const Icon(Icons.music_note_rounded, color: Color(0xFF211638), size: 30)),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(current?.title ?? 'Select your MP3', maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 5),
                  Text(_playing ? 'LIVE DJ SLOT ${_djSlot ?? ''}' : (_rtmpPublishUrl != null ? 'PAUSED • DJ SLOT ${_djSlot ?? ''} RESERVED' : 'DEVICE PLAYLIST'),
                    style: TextStyle(color: _playing ? const Color(0xFF7FE0B0) : _gold.withOpacity(0.85), fontSize: 10, letterSpacing: 1.5, fontWeight: FontWeight.w700)),
                  const SizedBox(height: 18),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      activeTrackColor: _gold, inactiveTrackColor: Colors.white24,
                      thumbColor: Colors.white, overlayColor: _gold.withOpacity(0.12),
                    ),
                    child: Slider(
                      min: 0, max: maxMs.toDouble(), value: value,
                      onChanged: _duration == Duration.zero ? null : (v) => _seek(Duration(milliseconds: v.round())),
                    ),
                  ),
                  Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                    Text(_time(_position), style: const TextStyle(color: Colors.white70, fontSize: 11)),
                    Text(_time(_duration), style: const TextStyle(color: Colors.white70, fontSize: 11)),
                  ]),
                  const SizedBox(height: 8),
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    IconButton(onPressed: () => setState(() => _shuffle = !_shuffle), icon: Icon(Icons.shuffle_rounded, color: _shuffle ? _gold : Colors.white54)),
                    IconButton(onPressed: _busy ? null : _playPrevious, icon: const Icon(Icons.skip_previous_rounded, color: Colors.white, size: 34)),
                    const SizedBox(width: 8),
                    GestureDetector(
                      onTap: _busy ? null : _togglePlay,
                      child: Container(width: 66, height: 66,
                        decoration: BoxDecoration(shape: BoxShape.circle, color: _gold, boxShadow: [BoxShadow(color: _gold.withOpacity(0.25), blurRadius: 18)]),
                        child: _busy ? const Padding(padding: EdgeInsets.all(20), child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFF211638)))
                          : Icon(_playing ? Icons.pause_rounded : Icons.play_arrow_rounded, color: const Color(0xFF211638), size: 40)),
                    ),
                    const SizedBox(width: 8),
                    IconButton(onPressed: _busy ? null : _playNext, icon: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 34)),
                    IconButton(onPressed: () => setState(() => _repeat = !_repeat), icon: Icon(Icons.repeat_rounded, color: _repeat ? _gold : Colors.white54)),
                  ]),
                  Row(children: [
                    const Icon(Icons.volume_down_rounded, color: Colors.white60, size: 18),
                    Expanded(child: Slider(
                      min: 0, max: 1, value: _volume,
                      activeColor: _gold, inactiveColor: Colors.white24,
                      onChanged: (v) async {
                        setState(() => _volume = v);
                        // Audio is monitored from the LiveKit room-return track;
                        // the slider changes the broadcast encoder gain below.
                        await _player.setVolume(0.0);
                      },
                      onChangeEnd: (v) async {
                        if (_playing && _selectedIndex >= 0) {
                          _position = await _player.getCurrentPosition() ?? _position;
                          await _cancelRtmp();
                          await _startRtmpAt(_position);
                        }
                      },
                    )),
                    const Icon(Icons.volume_up_rounded, color: Colors.white60, size: 18),
                  ]),
                  if (_rtmpPublishUrl != null)
                    TextButton.icon(onPressed: _busy ? null : _stopDj,
                      icon: const Icon(Icons.stop_circle_outlined, color: Color(0xFFFF8A8A)),
                      label: const Text('STOP DJ & RELEASE SLOT', style: TextStyle(color: Color(0xFFFFA0A0), fontSize: 11, letterSpacing: 0.8))),
                ],
              ),
            ),
            const SizedBox(height: 22),
            Row(children: [
              const Expanded(child: Text('YOUR PLAYLIST', style: TextStyle(color: _gold, fontSize: 13, fontWeight: FontWeight.w800, letterSpacing: 1.2))),
              Text('${_tracks.length} SONGS', style: const TextStyle(color: Colors.white54, fontSize: 10, fontWeight: FontWeight.w700)),
            ]),
            const SizedBox(height: 10),
            if (_tracks.isEmpty)
              Container(padding: const EdgeInsets.all(24), decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(18), border: Border.all(color: _gold.withOpacity(0.18))),
                child: Column(
                  children: [
                    const Icon(Icons.library_music_rounded, color: _gold, size: 36),
                    const SizedBox(height: 8),
                    const Text('Your playlist is empty', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    const Text(
                      'Add MP3 files. They stay on this device until you remove them or uninstall MINDO.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white60, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: _addMp3,
                      icon: const Icon(Icons.add),
                      label: const Text('ADD MP3'),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: _gold,
                        side: const BorderSide(color: _gold),
                      ),
                    ),
                  ],
                ),
              )
            else
              ...List.generate(_tracks.length, (index) {
                final track = _tracks[index];
                final selected = index == _selectedIndex;
                return Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  decoration: BoxDecoration(color: selected ? const Color(0xFF382651) : _panel, borderRadius: BorderRadius.circular(14), border: Border.all(color: selected ? _gold.withOpacity(0.65) : Colors.white.withOpacity(0.06))),
                  child: ListTile(
                    onTap: () => _playSelected(index),
                    leading: Container(width: 40, height: 40, decoration: BoxDecoration(color: _gold.withOpacity(0.13), borderRadius: BorderRadius.circular(11)), child: Icon(selected && _playing ? Icons.equalizer_rounded : Icons.music_note_rounded, color: _gold)),
                    title: Text(track.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.white, fontWeight: selected ? FontWeight.w800 : FontWeight.w600, fontSize: 13)),
                    subtitle: Text(selected && _playing ? 'NOW PLAYING • LIVE' : 'MP3 • SAVED ON DEVICE', style: const TextStyle(color: Colors.white54, fontSize: 10)),
                    trailing: IconButton(onPressed: () => _removeTrack(index), icon: const Icon(Icons.delete_outline_rounded, color: Colors.white54)),
                  ),
                );
              }),
            const SizedBox(height: 12),
            const Text('Up to 3 DJs can broadcast in one room. Your microphone and music are independent. Music pause stops only the DJ stream.', style: TextStyle(color: Colors.white54, fontSize: 11, height: 1.45)),
          ],
        ),
      ),
      ),
    );
  }
}

// Transparent music route with a non-hit-testing barrier, so room controls
// remain interactive while the minimized CD is visible.
class _MindoNonBlockingMusicRoute<T> extends PageRouteBuilder<T> {
  _MindoNonBlockingMusicRoute({required WidgetBuilder builder})
      : super(
          opaque: false,
          barrierDismissible: false,
          barrierColor: null,
          pageBuilder: (context, animation, secondaryAnimation) => builder(context),
          transitionsBuilder: (context, animation, secondaryAnimation, child) =>
              FadeTransition(opacity: animation, child: child),
        );

  @override
  Widget buildModalBarrier() =>
      const IgnorePointer(ignoring: true, child: SizedBox.expand());
}

// ============================================================
// CLOUDINARY PROFILE PHOTO UPLOAD
// ============================================================

Future<String?> uploadProfilePhotoToCloudinary(
  String imagePath,
) async {
  try {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse(
        'https://api.cloudinary.com/v1_1/tfeew7qa/image/upload',
      ),
    );

    request.fields['upload_preset'] =
        'mindo_profile_photos';

    request.files.add(
      await http.MultipartFile.fromPath(
        'file',
        imagePath,
      ),
    );

    final response =
        await request.send();

    final responseBody =
        await response.stream.bytesToString();

    if (response.statusCode >= 200 &&
        response.statusCode < 300) {
      final data =
          jsonDecode(responseBody);

      return data['secure_url']
          ?.toString();
    }

    return null;
  } catch (_) {
    return null;
  }
}

// ROOM COVER IMAGE UPLOAD
Future<String?> uploadRoomCoverToCloudinary(
  String imagePath,
) async {
  try {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse(
        'https://api.cloudinary.com/v1_1/tfeew7qa/image/upload',
      ),
    );

    request.fields['upload_preset'] = 'mindo_room_covers';

    request.files.add(
      await http.MultipartFile.fromPath(
        'file',
        imagePath,
      ),
    );

    final response = await request.send();
    final responseBody = await response.stream.bytesToString();

    if (response.statusCode >= 200 &&
        response.statusCode < 300) {
      final data = jsonDecode(responseBody);
      return data['secure_url']?.toString();
    }

    return null;
  } catch (e) {
    return null;
  }
}


// ============================================================
// MINDO WELCOME VOICE (NO VISIBLE CONTROLS)
// ============================================================

class MindoWelcomeVoice {
  MindoWelcomeVoice._();

  static final MindoWelcomeVoice instance = MindoWelcomeVoice._();
  final FlutterTts _tts = FlutterTts();
  bool _initialized = false;
  bool _speaking = false;

  Future<void> _initialize() async {
    if (_initialized) return;

    // Configure the native speech engine before requesting playback. Keep
    // voice discovery optional because some Android devices return no list
    // until their speech-services data has finished loading.
    await _tts.setLanguage('en-US');
    await _tts.setSpeechRate(0.46);
    await _tts.setPitch(1.04);
    await _tts.setVolume(1.0);
    await _tts.awaitSpeakCompletion(true);

    try {
      final voices = await _tts.getVoices.timeout(
        const Duration(seconds: 3),
        onTimeout: () => <dynamic>[],
      );
      if (voices is List) {
        for (final item in voices) {
          if (item is Map) {
            final name = (item['name'] ?? '').toString();
            final locale = (item['locale'] ?? '').toString();
            final isEnglish = locale.toLowerCase().startsWith('en');
            final isFemale = name.toLowerCase().contains('female');
            if (isEnglish && isFemale && name.isNotEmpty && locale.isNotEmpty) {
              await _tts.setVoice({'name': name, 'locale': locale});
              break;
            }
          }
        }
      }
    } catch (e) {
      // Use the device's default voice if optional voice selection fails.
      debugPrint('MINDO welcome voice selection skipped: $e');
    }

    _initialized = true;
  }

  Future<void> _speak(String message) async {
    if (_speaking) return;
    _speaking = true;
    try {
      await _initialize();
      await _tts.stop();
      // Give Android a moment to release any previous audio focus before TTS.
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final result = await _tts.speak(message).timeout(
        const Duration(seconds: 25),
      );
      debugPrint('MINDO welcome voice playback result: $result');
    } catch (e) {
      debugPrint('MINDO welcome voice playback failed: $e');
      // Reset initialization so a later app entry can retry the TTS engine.
      _initialized = false;
    } finally {
      _speaking = false;
    }
  }

  Future<void> welcomeBack() =>
      _speak('Welcome back to MINDO Voice Chat!');

  Future<void> firstWelcome() => _speak(
        "Welcome to MINDO Voice Chat! Thanks for joining us. We're happy to have you here!",
      );
}

// ============================================================
// AUTH GATE
// ============================================================

class AuthGate extends StatefulWidget {
  const AuthGate({super.key});

  @override
  State<AuthGate> createState() =>
      _AuthGateState();
}

class _AuthGateState
    extends State<AuthGate> {
  bool loading = true;
  String? token;

  @override
  void initState() {
    super.initState();
    checkLogin();
  }


Future<void> checkLogin() async {
  try {
    final prefs = await SharedPreferences.getInstance();
    final savedToken = prefs.getString('token');

    if (!mounted) return;

    setState(() {
      token = savedToken;
      loading = false;
    });

    if (savedToken != null && savedToken.isNotEmpty) {
      Future.delayed(
        const Duration(milliseconds: 1400),
        () => MindoWelcomeVoice.instance.welcomeBack(),
      );
    }
  } catch (e) {
    debugPrint('AuthGate checkLogin error: $e');

    if (!mounted) return;

    setState(() {
      token = null;
      loading = false;
    });
  }
}


  String countryFlag(String country) {
    const flags = {
      'Pakistan': '🇵🇰',
      'India': '🇮🇳',
      'United Arab Emirates': '🇦🇪',
      'United Kingdom': '🇬🇧',
      'Saudi Arabia': '🇸🇦',
      'Bangladesh': '🇧🇩',
      'Nepal': '🇳🇵',
      'Qatar': '🇶🇦',
      'Kuwait': '🇰🇼',
      'Oman': '🇴🇲',
      'Bahrain': '🇧🇭',
      'United States': '🇺🇸',
      'Canada': '🇨🇦',
      'Australia': '🇦🇺',
      'Germany': '🇩🇪',
      'France': '🇫🇷',
      'Turkey': '🇹🇷',
    };
    return flags[country] ?? '🌍';
  }

  @override
  Widget build(
    BuildContext context,
  ) {
    if (loading) {
      return const Scaffold(
        body: Center(
          child:
              CircularProgressIndicator(),
        ),
      );
    }

    if (token == null ||
        token!.isEmpty) {
      return const LoginScreen();
    }

    return HomeScreen(
      token: token!,
    );
  }
}

// ============================================================
// LOGIN
// ============================================================

class LoginScreen
    extends StatefulWidget {
  const LoginScreen({
    super.key,
  });

  @override
  State<LoginScreen> createState() =>
      _LoginScreenState();
}

class _LoginScreenState
    extends State<LoginScreen> {
  final emailController =
      TextEditingController();

  final passwordController =
      TextEditingController();

  bool loading = false;
  bool obscure = true;

  Future<void> login() async {
    final email =
        emailController.text.trim();

    final password =
        passwordController.text;

    if (email.isEmpty ||
        password.isEmpty) {
      showMessage(
        'Email/phone and password required',
      );
      return;
    }

    final permissionsGranted = await _requestMindoAccountPermissions(context);
    if (!permissionsGranted || !mounted) return;

    setState(() {
      loading = true;
    });

    try {
      final data =
          await api.login(
        email,
        password,
      );

      final token =
          data['token']?.toString();

      if (token == null ||
          token.isEmpty) {
        throw Exception(
          'Token not received',
        );
      }

      final prefs =
          await SharedPreferences
              .getInstance();

      await prefs.setString(
        'token',
        token,
      );

      if (!mounted) return;

      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) =>
              HomeScreen(
            token: token,
          ),
        ),
      );
      Future.delayed(
        const Duration(milliseconds: 1400),
        () => MindoWelcomeVoice.instance.welcomeBack(),
      );
    } catch (e) {
      showMessage(
        e.toString().replaceFirst(
              'Exception: ',
              '',
            ),
      );
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  void showMessage(
    String message,
  ) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(
      SnackBar(
        content: Text(message),
      ),
    );
  }

  void socialLogin(String provider) {
    showMessage(
      '$provider login will be connected next.',
    );
  }

  InputDecoration fieldDecoration({
    required String hint,
    required IconData icon,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      hintText: hint,
      hintStyle: const TextStyle(
        color: Color(0xFF8E8795),
        fontSize: 17,
      ),
      prefixIcon: Icon(
        icon,
        color: const Color(0xFF5F2DB8),
      ),
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: Colors.white.withOpacity(0.92),
      contentPadding:
          const EdgeInsets.symmetric(
        vertical: 18,
        horizontal: 18,
      ),
      border: OutlineInputBorder(
        borderRadius:
            BorderRadius.circular(18),
        borderSide: BorderSide.none,
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius:
            BorderRadius.circular(18),
        borderSide: const BorderSide(
          color: Color(0xFFE0D8E8),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius:
            BorderRadius.circular(18),
        borderSide: const BorderSide(
          color: Color(0xFF7B3FC6),
          width: 1.5,
        ),
      ),
    );
  }

@override
Widget build(BuildContext context) {
  const midnight = Color(0xFF10051F);
  const deepPurple = Color(0xFF28103D);
  const royalPurple = Color(0xFF7026A8);
  const gold = Color(0xFFFFD76A);
  const magenta = Color(0xFFE83EAD);

  final fieldBorder = OutlineInputBorder(
    borderRadius: BorderRadius.circular(18),
    borderSide: BorderSide(
      color: gold.withOpacity(0.38),
      width: 1,
    ),
  );

return Scaffold(
  backgroundColor: midnight,
  body: Container(
    decoration: BoxDecoration(
      image: DecorationImage(
        image: AssetImage('assets/auth_background_new.png'),
        fit: BoxFit.cover,
      ),
    ),
    child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 26, 24, 30),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 112,
                    height: 112,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: gold,
                        width: 2,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: magenta.withOpacity(0.40),
                          blurRadius: 28,
                          spreadRadius: 2,
                        ),
                      ],
                    ),
                    child: ClipOval(
                      child: Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                        width: 112,
                        height: 112,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  const Text(
                    'MINDO',
                    style: TextStyle(
                      color: gold,
                      fontSize: 38,
                      fontWeight: FontWeight.w900,
                      letterSpacing: 3,
                    ),
                  ),
                  const SizedBox(height: 3),
                  const Text(
                    'VOICE CHAT',
                    style: TextStyle(
                      color: Color(0xFFE7B9FF),
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 4,
                    ),
                  ),
                  const SizedBox(height: 9),
                  Text(
                    'Talk  •  Meet  •  Connect',
                    style: TextStyle(
                      color: Colors.white.withOpacity(0.70),
                      fontSize: 14,
                      letterSpacing: 1,
                    ),
                  ),
                  const SizedBox(height: 34),

                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: loading
                              ? null
                              : () => socialLogin('Google'),
                          icon: const Icon(
                            Icons.g_mobiledata_rounded,
                            size: 30,
                          ),
                          label: const Text('Google'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: deepPurple,
                            side: BorderSide(
                              color: gold.withOpacity(0.55),
                            ),
                            padding: const EdgeInsets.symmetric(
                              vertical: 16,
                              horizontal: 8,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: loading
                              ? null
                              : () => socialLogin('Facebook'),
                          icon: const Icon(
                            Icons.facebook_rounded,
                            size: 25,
                          ),
                          label: const Text('Facebook'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            backgroundColor: deepPurple,
                            side: BorderSide(
                              color: gold.withOpacity(0.55),
                            ),
                            padding: const EdgeInsets.symmetric(
                              vertical: 16,
                              horizontal: 8,
                            ),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(16),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 25),

                  Row(
                    children: [
                      Expanded(
                        child: Divider(
                          color: Colors.white.withOpacity(0.28),
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 14),
                        child: Text(
                          'OR',
                          style: TextStyle(
                            color: gold,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      Expanded(
                        child: Divider(
                          color: Colors.white.withOpacity(0.28),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 28),

                  const Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Welcome Back',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 27,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  const SizedBox(height: 7),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Login to your MINDO account',
                      style: TextStyle(
                        color: Colors.white.withOpacity(0.66),
                        fontSize: 14,
                      ),
                    ),
                  ),
                  const SizedBox(height: 22),

                  TextField(
                    controller: emailController,
                    keyboardType: TextInputType.emailAddress,
                    style: const TextStyle(color: Colors.white),
                    cursorColor: gold,
                    decoration: InputDecoration(
                      hintText: 'Email or Phone',
                      hintStyle: const TextStyle(
                        color: Colors.white60,
                      ),
                      prefixIcon: const Icon(
                        Icons.person_outline_rounded,
                        color: gold,
                      ),
                      filled: true,
                      fillColor: deepPurple.withOpacity(0.85),
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: 19,
                        horizontal: 18,
                      ),
                      border: fieldBorder,
                      enabledBorder: fieldBorder,
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(18),
                        borderSide: const BorderSide(
                          color: gold,
                          width: 1.8,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),

                  TextField(
                    controller: passwordController,
                    obscureText: obscure,
                    style: const TextStyle(color: Colors.white),
                    cursorColor: gold,
                    decoration: InputDecoration(
                      hintText: 'Password',
                      hintStyle: const TextStyle(
                        color: Colors.white60,
                      ),
                      prefixIcon: const Icon(
                        Icons.lock_outline_rounded,
                        color: gold,
                      ),
                      suffixIcon: IconButton(
                        onPressed: () {
                          setState(() {
                            obscure = !obscure;
                          });
                        },
                        icon: Icon(
                          obscure
                              ? Icons.visibility_off_rounded
                              : Icons.visibility_rounded,
                          color: gold,
                        ),
                      ),
                      filled: true,
                      fillColor: deepPurple.withOpacity(0.85),
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: 19,
                        horizontal: 18,
                      ),
                      border: fieldBorder,
                      enabledBorder: fieldBorder,
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(18),
                        borderSide: const BorderSide(
                          color: gold,
                          width: 1.8,
                        ),
                      ),
                    ),
                  ),

                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: () {
                        showMessage(
                          'Password reset will be connected next.',
                        );
                      },
                      child: const Text(
                        'Forgot Password?',
                        style: TextStyle(
                          color: gold,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),

                  Container(
                    width: double.infinity,
                    height: 58,
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [
                          Color(0xFFE83EAD),
                          Color(0xFF9229D0),
                        ],
                      ),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(
                        color: gold.withOpacity(0.80),
                        width: 1,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: magenta.withOpacity(0.30),
                          blurRadius: 18,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: ElevatedButton(
                      onPressed: loading ? null : login,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.transparent,
                        disabledBackgroundColor: Colors.transparent,
                        shadowColor: Colors.transparent,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18),
                        ),
                      ),
                      child: loading
                          ? const SizedBox(
                              width: 24,
                              height: 24,
                              child: CircularProgressIndicator(
                                color: Colors.white,
                                strokeWidth: 2.5,
                              ),
                            )
                          : const Text(
                              'LOGIN',
                              style: TextStyle(
                                fontSize: 17,
                                fontWeight: FontWeight.w900,
                                letterSpacing: 2,
                              ),
                            ),
                    ),
                  ),

                  const SizedBox(height: 27),
                  Wrap(
                    alignment: WrapAlignment.center,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        "Don't have an account? ",
                        style: TextStyle(
                          color: Colors.white.withOpacity(0.72),
                        ),
                      ),
                      TextButton(
                        onPressed: () {
                          Navigator.push(
                            context,
                            MaterialPageRoute(
                              builder: (_) => const RegisterScreen(),
                            ),
                          );
                        },
                        child: const Text(
                          'Register Now',
                          style: TextStyle(
                            color: gold,
                            fontWeight: FontWeight.w900,
                          ),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
}

// ============================================================
// REGISTER
// ============================================================

class RegisterScreen
    extends StatefulWidget {
  const RegisterScreen({
    super.key,
  });

  @override
  State<RegisterScreen> createState() =>
      _RegisterScreenState();
}

class _RegisterScreenState
    extends State<RegisterScreen> {
  final nameController =
      TextEditingController();

  final emailController =
      TextEditingController();

  final passwordController =
      TextEditingController();

  final ImagePicker _picker =
      ImagePicker();

  XFile? selectedImage;
  String birthday = '';
  String country = '';
  String gender = '';
  bool loading = false;

  final List<String> countries = const [
    'Pakistan',
    'India',
    'United Arab Emirates',
    'United Kingdom',
    'Saudi Arabia',
    'Bangladesh',
    'Nepal',
    'Qatar',
    'Kuwait',
    'Oman',
    'Bahrain',
    'United States',
    'Canada',
    'Australia',
    'Germany',
    'France',
    'Turkey',
  ];

  final List<String> genders = const [
    'Male',
    'Female',
  ];

  Future<void> pickBirthday() async {
    final now = DateTime.now();
    DateTime initialDate =
        DateTime(now.year - 18, now.month, now.day);

    final selected = await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate: DateTime(1900),
      lastDate: now,
      helpText: 'Select your birthday',
    );

    if (selected == null || !mounted) return;

    final month = selected.month.toString().padLeft(2, '0');
    final day = selected.day.toString().padLeft(2, '0');

    setState(() {
      birthday = '${selected.year}-$month-$day';
    });
  }

  Future<void> pickProfileImage(ImageSource source) async {
    try {
      // The system photo picker does not require broad gallery/storage access.
      // Only request runtime permission when the user chooses the camera.
      if (source == ImageSource.camera) {
        final status = await Permission.camera.request();
        if (!status.isGranted) {
          if (status.isPermanentlyDenied || status.isRestricted) {
            final openSettings = await showDialog<bool>(
              context: context,
              builder: (dialogContext) => AlertDialog(
                title: const Text('Camera permission required'),
                content: const Text(
                  'Allow camera access in app settings to take a profile photo.',
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, false),
                    child: const Text('Cancel'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext, true),
                    child: const Text('Open Settings'),
                  ),
                ],
              ),
            );
            if (openSettings == true) await openAppSettings();
          } else {
            showMessage('Camera permission is needed to take a profile photo.');
          }
          return;
        }
      }
      final image = await _picker.pickImage(
        source: source,
        imageQuality: 80,
        maxWidth: 800,
        maxHeight: 800,
      );

      if (image == null || !mounted) return;
      final croppedImage = await _cropMindoDpSquare(context, image);
      if (croppedImage == null || !mounted) return;

      setState(() {
        selectedImage = croppedImage;
      });
    } catch (e) {
      showMessage('Image select failed: $e');
    }
  }

  void showImageOptions() {
    showModalBottomSheet(
      context: context,
      builder: (context) {
        return SafeArea(
          child: Wrap(
            children: [
              ListTile(
                leading: const Icon(Icons.photo_library),
                title: const Text('Choose from Gallery'),
                onTap: () {
                  Navigator.pop(context);
                  pickProfileImage(ImageSource.gallery);
                },
              ),
              ListTile(
                leading: const Icon(Icons.camera_alt),
                title: const Text('Take Photo'),
                onTap: () {
                  Navigator.pop(context);
                  pickProfileImage(ImageSource.camera);
                },
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> register() async {
    final name = nameController.text.trim();
    final email = emailController.text.trim();
    final password = passwordController.text;

    if (name.isEmpty || email.isEmpty || password.isEmpty) {
      showMessage('Please fill all fields');
      return;
    }

    if (birthday.isEmpty) {
      showMessage('Please choose your birthday');
      return;
    }

    if (country.isEmpty) {
      showMessage('Please choose your country');
      return;
    }

    if (gender.isEmpty) {
      showMessage('Please choose your gender');
      return;
    }

    if (password.length < 6) {
      showMessage('Password must be at least 6 characters');
      return;
    }

    // Required permissions must be granted before account creation.
    final permissionsGranted = await _requestMindoAccountPermissions(context);
    if (!permissionsGranted || !mounted) return;

    setState(() {
      loading = true;
    });

    try {
      final data = await api.register(
        name,
        email,
        password,
      );

      final token = data['token']?.toString();

      if (token == null || token.isEmpty) {
        throw Exception(
          'Registration successful but token missing',
        );
      }

      // Save the registration profile details after the account
      // is created because the auth endpoint creates the account first.
      await api.saveProfileDetails(
        token,
        name,
        '',
        birthday,
        country: country,
        gender: gender,
      );

      if (selectedImage != null) {
        final avatarUrl =
            await uploadProfilePhotoToCloudinary(
          selectedImage!.path,
        );

        if (avatarUrl == null) {
          throw Exception('Profile photo upload failed');
        }

        await api.saveProfilePhoto(
          token,
          avatarUrl,
        );
      }

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('token', token);

      if (!mounted) return;

      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(
          builder: (_) => HomeScreen(token: token),
        ),
        (route) => false,
      );
      Future.delayed(
        const Duration(milliseconds: 1400),
        () => MindoWelcomeVoice.instance.firstWelcome(),
      );
    } catch (e) {
      showMessage(
        e.toString().replaceFirst('Exception: ', ''),
      );
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  void showMessage(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }
    
Widget _registerField({
  required TextEditingController controller,
  required String label,
  required String hint,
  required IconData icon,
  TextInputType keyboardType = TextInputType.text,
  bool obscureText = false,
}) {
  const gold = Color(0xFFFFD76A);

  return TextField(
    controller: controller,
    keyboardType: keyboardType,
    obscureText: obscureText,
    style: const TextStyle(color: Colors.white),
    cursorColor: gold,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      labelStyle: const TextStyle(color: gold),
      hintStyle: const TextStyle(color: Colors.white60),
      prefixIcon: Icon(icon, color: gold),
      filled: true,
      fillColor: const Color(0xFF38205A),
      contentPadding: const EdgeInsets.symmetric(
        vertical: 18,
        horizontal: 18,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(
          color: gold.withOpacity(0.35),
        ),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(
          color: gold.withOpacity(0.35),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: const BorderSide(
          color: gold,
          width: 1.8,
        ),
      ),
    ),
  );
}

Widget _registerDropdown({
  required String label,
  required IconData icon,
  required String value,
  required List<String> items,
  required ValueChanged<String?> onChanged,
}) {
  const gold = Color(0xFFFFD76A);

  return DropdownButtonFormField<String>(
    value: items.contains(value) ? value : null,
    dropdownColor: const Color(0xFF38205A),
    style: const TextStyle(color: Colors.white),
    decoration: InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: gold),
      prefixIcon: Icon(icon, color: gold),
      filled: true,
      fillColor: const Color(0xFF38205A),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(
          color: gold.withOpacity(0.35),
        ),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: const BorderSide(
          color: gold,
          width: 1.8,
        ),
      ),
    ),
    items: items.map((item) {
      return DropdownMenuItem<String>(
        value: item,
        child: Text(item),
      );
    }).toList(),
    onChanged: onChanged,
  );
}

Widget _registerDisplayField({
  required String label,
  required String value,
  required IconData icon,
}) {
  const gold = Color(0xFFFFD76A);

  return InputDecorator(
    decoration: InputDecoration(
      labelText: label,
      labelStyle: const TextStyle(color: gold),
      prefixIcon: Icon(icon, color: gold),
      filled: true,
      fillColor: const Color(0xFF38205A),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(18),
        borderSide: BorderSide(
          color: gold.withOpacity(0.35),
        ),
      ),
    ),
    child: Text(
      value,
      style: TextStyle(
        color: value == 'Select your birthday'
            ? Colors.white60
            : Colors.white,
      ),
    ),
  );
}

Widget build(BuildContext context) {
  ImageProvider<Object>? avatarImage;

  if (selectedImage != null) {
    avatarImage = FileImage(File(selectedImage!.path));
  }

  return Scaffold(
    backgroundColor: const Color(0xFF09051B),
    appBar: AppBar(
      backgroundColor: const Color(0xFF09051B),
      elevation: 0,
      iconTheme: const IconThemeData(color: Colors.white),
      title: const Text(
        'Create Account',
        style: TextStyle(
          color: Colors.white,
          fontWeight: FontWeight.bold,
        ),
      ),
    ),

body: Container(
  decoration: const BoxDecoration(
    image: DecorationImage(
      image: AssetImage('assets/auth_background_new.png'),
      fit: BoxFit.cover,
    ),
  ),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(24, 18, 24, 30),
          child: Column(
            children: [
              GestureDetector(
                onTap: loading ? null : showImageOptions,
                child: Container(
                  width: 138,
                  height: 138,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: const Color(0xFFFFD76A),
                      width: 2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFFF35D3)
                            .withOpacity(0.35),
                        blurRadius: 28,
                        spreadRadius: 5,
                      ),
                    ],
                  ),
                  child: CircleAvatar(
                    backgroundColor: const Color(0xFF21103D),
                    backgroundImage: avatarImage,
                    child: avatarImage == null
                        ? const Icon(
                            Icons.person,
                            size: 72,
                            color: Color(0xFFCC8BFF),
                          )
                        : null,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Text(
                'Add Profile Photo',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                ),
              ),
              const SizedBox(height: 24),

              _registerField(
                controller: nameController,
                label: 'Name',
                hint: 'Enter your name',
                icon: Icons.person_outline,
              ),
              const SizedBox(height: 12),

              _registerField(
                controller: emailController,
                label: 'Email',
                hint: 'Enter your email',
                icon: Icons.mail_outline,
                keyboardType: TextInputType.emailAddress,
              ),
              const SizedBox(height: 12),

              _registerDropdown(
                label: 'Country',
                icon: Icons.language,
                value: country,
                items: countries,
                onChanged: (value) {
                  if (value != null) {
                    setState(() => country = value);
                  }
                },
              ),
              const SizedBox(height: 12),

              _registerDropdown(
                label: 'Gender',
                icon: Icons.people_outline,
                value: gender,
                items: genders,
                onChanged: (value) {
                  if (value != null) {
                    setState(() => gender = value);
                  }
                },
              ),
              const SizedBox(height: 12),

              InkWell(
                onTap: loading ? null : pickBirthday,
                borderRadius: BorderRadius.circular(16),
                child: _registerDisplayField(
                  label: 'Birthday',
                  value: birthday.isEmpty
                      ? 'Select your birthday'
                      : birthday,
                  icon: Icons.calendar_month_outlined,
                ),
              ),
              const SizedBox(height: 12),

              _registerField(
                controller: passwordController,
                label: 'Password',
                hint: 'Create a password',
                icon: Icons.lock_outline,
                obscureText: true,
              ),
              const SizedBox(height: 28),

              SizedBox(
                width: double.infinity,
                height: 58,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [
                        Color(0xFFFF3EAA),
                        Color(0xFFB600FF),
                      ],
                    ),
                    borderRadius: BorderRadius.circular(30),
                    border: Border.all(
                      color: const Color(0xFFFFD76A),
                      width: 1.5,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFFF29CB)
                            .withOpacity(0.35),
                        blurRadius: 18,
                      ),
                    ],
                  ),
                  child: ElevatedButton(
                    onPressed: loading ? null : register,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.transparent,
                      shadowColor: Colors.transparent,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(30),
                      ),
                    ),
                    child: loading
                        ? const CircularProgressIndicator(
                            color: Colors.white,
                          )
                        : const Text(
                            'CREATE ACCOUNT  →',
                            style: TextStyle(
                              color: Colors.white,
                              fontSize: 17,
                              fontWeight: FontWeight.w900,
                            ),
                          ),
                  ),
                ),
              ),
              const SizedBox(height: 22),

              Wrap(
                alignment: WrapAlignment.center,
                children: [
                  const Text(
                    'Already have an account? ',
                    style: TextStyle(color: Colors.white70),
                  ),
                  GestureDetector(
                    onTap: () => Navigator.pop(context),
                    child: const Text(
                      'Login Now',
                      style: TextStyle(
                        color: Color(0xFFFFD76A),
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );
}
}

// The app keeps a single minimized-room state while navigating between rooms.
class _MindoMinimizedRoomData {
  final String coverUrl;
  final String roomId;
  const _MindoMinimizedRoomData(this.coverUrl, this.roomId);
}

final ValueNotifier<_MindoMinimizedRoomData?> _mindoMinimizedRoom =
    ValueNotifier<_MindoMinimizedRoomData?>(null);

// ============================================================
// HOME
// ============================================================

class HomeScreen
    extends StatefulWidget {
  final String token;
  final String? minimizedRoomCoverUrl;
  final String? minimizedRoomId;

  const HomeScreen({
    super.key,
    required this.token,
    this.minimizedRoomCoverUrl,
    this.minimizedRoomId,
  });

  @override
  State<HomeScreen> createState() =>
      _HomeScreenState();
}

class _HomeScreenState
    extends State<HomeScreen> with WidgetsBindingObserver {
  int selectedIndex = 0;
  final GlobalKey<_RoomsScreenState> _roomsScreenKey =
      GlobalKey<_RoomsScreenState>();
  Timer? _globalPresenceTimer;
  bool _isClosingMinimizedRoom = false;

  Future<void> _exitMinimizedRoom() async {
    if (_isClosingMinimizedRoom) return;
    setState(() => _isClosingMinimizedRoom = true);

    // Let the floating chip fade/scale away before closing its route.
    await Future.delayed(const Duration(milliseconds: 170));

    final roomId = _mindoMinimizedRoom.value?.roomId ??
        widget.minimizedRoomId;
    if (roomId != null && roomId.isNotEmpty) {
      try {
        await api.leaveRoom(widget.token, roomId);
      } catch (e) {
        debugPrint('Minimized room leave request failed: $e');
      }
    }

    _mindoMinimizedRoom.value = null;
    if (!mounted) return;
    final navigator = Navigator.of(context);
    final currentRoute = ModalRoute.of(context);

    // Remove the room route and the temporary minimized HomeScreen route
    // without running reverse transitions. This reveals the original Home
    // route directly, avoiding the visible screen jump.
    if (currentRoute != null && navigator.canPop()) {
      try {
        navigator.removeRouteBelow(currentRoute);
      } catch (e) {
        debugPrint('Removing minimized room route failed: $e');
      }
      if (mounted) {
        try {
          navigator.removeRoute(currentRoute);
        } catch (e) {
          debugPrint('Removing minimized overlay route failed: $e');
        }
      }
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (widget.minimizedRoomCoverUrl != null) {
      _mindoMinimizedRoom.value = _MindoMinimizedRoomData(
        widget.minimizedRoomCoverUrl!,
        widget.minimizedRoomId ?? '',
      );
    }
    if (widget.minimizedRoomCoverUrl == null) {
      _sendGlobalPresenceHeartbeat();
      _globalPresenceTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        _sendGlobalPresenceHeartbeat();
      });
    }
  }

  Future<void> _sendGlobalPresenceHeartbeat() async {
    try {
      await api.heartbeatGlobalPresence(widget.token);
    } catch (e) {
      debugPrint('Global presence heartbeat failed: $e');
    }
  }

  Future<void> _endGlobalPresence() async {
    try {
      await api.endGlobalPresence(widget.token);
    } catch (e) {
      debugPrint('Global presence end failed: $e');
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (widget.minimizedRoomCoverUrl != null) return;
    if (state == AppLifecycleState.resumed) {
      _sendGlobalPresenceHeartbeat();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.inactive) {
      _endGlobalPresence();
    }
  }

  @override
  void dispose() {
    _globalPresenceTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    if (widget.minimizedRoomCoverUrl == null) _endGlobalPresence();
    super.dispose();
  }

final titles = const [
  'Voice Rooms',
  'Events',
  'Messages',
  'Profile',
];

  @override
  Widget build(
    BuildContext context,
  ) {
final pages = [
  RoomsScreen(
    key: _roomsScreenKey,
    token: widget.token,
  ),
  const EventsScreen(),
  MessagesScreen(),
  ProfileScreen(
    token: widget.token,
  ),
];

    return Stack(
      children: [
        Scaffold(
      extendBodyBehindAppBar: selectedIndex == 3,
      appBar: selectedIndex == 0 ? null : AppBar(
        toolbarHeight: selectedIndex == 3 ? 48 : null,
        backgroundColor: selectedIndex == 3
            ? Colors.transparent
            : null,
        surfaceTintColor: selectedIndex == 3
            ? Colors.transparent
            : null,
        elevation: selectedIndex == 3 ? 0 : null,
        foregroundColor: selectedIndex == 3
            ? const Color(0xFFFFD54F)
            : null,
        title: Text(
          titles[selectedIndex],
          style: selectedIndex == 3
              ? const TextStyle(
                  color: Color(0xFFFFD54F),
                  fontWeight: FontWeight.bold,
                )
              : null,
        ),
        centerTitle: true,
      ),
      body: pages[selectedIndex],
bottomNavigationBar: SafeArea(
  top: false,
  child: SizedBox(
    width: double.infinity,
    height: 72,
    child: Stack(
      fit: StackFit.expand,
      children: [
        Image.asset(
          'assets/home_bottom_buttons_navigate.png',
          fit: BoxFit.fill,
          alignment: Alignment.center,
        ),
        Row(
          children: List.generate(4, (index) {
            return Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (index == 0 && selectedIndex == 0) {
                    // Rooms is already selected; return its inner Mine tab to Popular.
                    _roomsScreenKey.currentState?.showPopularHome();
                  } else {
                    setState(() => selectedIndex = index);
                  }
                },
                child: const SizedBox.expand(),
              ),
            );
          }),
        ),
      ],
    ),
  ),
),
        ),
        ValueListenableBuilder<_MindoMinimizedRoomData?>(
          valueListenable: _mindoMinimizedRoom,
          builder: (context, minimizedRoom, _) {
            if (minimizedRoom == null) return const SizedBox.shrink();
            return Positioned.fill(
              child: AnimatedOpacity(
                opacity: _isClosingMinimizedRoom ? 0 : 1,
                duration: const Duration(milliseconds: 170),
                curve: Curves.easeOut,
                child: AnimatedScale(
                  scale: _isClosingMinimizedRoom ? 0.92 : 1,
                  duration: const Duration(milliseconds: 170),
                  curve: Curves.easeOut,
                  child: _MindoFloatingRoomOverlay(
                    key: const ValueKey('mindo_single_floating_room'),
                    coverImageUrl: minimizedRoom.coverUrl,
                    onOpen: () {
                      _mindoMinimizedRoom.value = null;
                      Navigator.of(context).pop();
                    },
                    onExit: _exitMinimizedRoom,
                  ),
                ),
              ),
            );
          },
        ),
      ],
    );
  }

  Widget _buildMindoNavItem(
    int index,
    String label,
    IconData icon,
    List<Color> colors,
  ) {
    final isSelected = selectedIndex == index;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: () {
          if (index == 0 && selectedIndex == 0) {
            // Rooms is already selected; return its inner Mine tab to Popular.
            _roomsScreenKey.currentState?.showPopularHome();
          } else {
            setState(() => selectedIndex = index);
          }
        },
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          margin: const EdgeInsets.symmetric(horizontal: 3),
          padding: EdgeInsets.symmetric(
            vertical: isSelected ? 7 : 5,
            horizontal: 2,
          ),
          decoration: BoxDecoration(
            gradient: isSelected
                ? LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      colors[0].withOpacity(0.28),
                      colors[1].withOpacity(0.13),
                    ],
                  )
                : null,
            color: isSelected ? null : const Color(0xFF2A1A36),
            borderRadius: BorderRadius.circular(17),
            border: Border.all(
              color: isSelected
                  ? colors[0].withOpacity(0.75)
                  : Colors.white.withOpacity(0.07),
              width: isSelected ? 1.1 : 0.7,
            ),
            boxShadow: isSelected
                ? [
                    BoxShadow(
                      color: colors[0].withOpacity(0.22),
                      blurRadius: 12,
                      spreadRadius: 0.5,
                    ),
                  ]
                : [],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 38,
                height: 34,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: isSelected
                        ? colors
                        : [
                            colors[0].withOpacity(0.24),
                            colors[1].withOpacity(0.18),
                          ],
                  ),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: colors[0].withOpacity(isSelected ? 0.9 : 0.28),
                  ),
                ),
                child: Icon(
                  icon,
                  size: isSelected ? 22 : 20,
                  color: isSelected ? const Color(0xFF190D22) : colors[0],
                ),
              ),

            ],
          ),
        ),
      ),
    );
  }
}

// ============================================================
// ROOMS
// ============================================================


class _MindoFloatingRoomOverlay extends StatefulWidget {
  final String coverImageUrl;
  final VoidCallback onOpen;
  final VoidCallback onExit;

  const _MindoFloatingRoomOverlay({
    Key? key,
    required this.coverImageUrl,
    required this.onOpen,
    required this.onExit,
  }) : super(key: key);

  @override
  State<_MindoFloatingRoomOverlay> createState() => _MindoFloatingRoomOverlayState();
}

class _MindoFloatingRoomOverlayState extends State<_MindoFloatingRoomOverlay> {
  Offset _position = const Offset(0, 0);
  bool _positionInitialized = false;

  @override
  Widget build(BuildContext context) {
    // Final display width requested: 150 logical pixels.
    // Match the current tight-cropped PNG (523 x 337) without distortion.
    const width = 150.0;
    const height = width * 337 / 523;
    const scale = width / 258.0;
    const assetScale = width / 523.0;

    return LayoutBuilder(builder: (context, constraints) {
      final availableWidth = constraints.maxWidth;
      final maxLeft = math.max(0.0, availableWidth - width);
      final maxTop = math.max(0.0, constraints.maxHeight - height);

      if (!_positionInitialized) {
        _position = Offset(
          maxLeft,
          math.max(90.0, constraints.maxHeight * .56)
              .clamp(0.0, maxTop)
              .toDouble(),
        );
        _positionInitialized = true;
      }

      final left = _position.dx.clamp(0.0, maxLeft).toDouble();
      final top = _position.dy.clamp(0.0, maxTop).toDouble();

      return Stack(
        fit: StackFit.expand,
        clipBehavior: Clip.none,
        children: [
          Positioned(
            left: left,
            top: top,
            width: width,
            height: height,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // Keep free two-axis movement and clamp the full 150px widget
              // inside the available screen area.
              onPanUpdate: (details) {
                setState(() {
                  _position = Offset(
                    (_position.dx + details.delta.dx)
                        .clamp(0.0, maxLeft)
                        .toDouble(),
                    (_position.dy + details.delta.dy)
                        .clamp(0.0, maxTop)
                        .toDouble(),
                  );
                });
              },
              onTap: widget.onOpen,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Floating-window DP: 3% larger than the previous update.
                  // Shift the DP 1.3% to the right while preserving prior vertical offsets.
                  // Compensate for growth so resizing does not move the DP center.
                  Positioned(
                    left: (49.35 * scale)
                        - ((68 * scale * 1.05 * 1.05 * 1.10 * 1.15 * 1.08 * 1.05 * 1.03 * 0.03) / 2)
                        - (width * 0.015)
                        - (width * 0.02)
                        - (width * 0.03)
                        - (width * 0.017)
                        - (width * 0.02)
                        + (width * 0.013),
                    top: (45 * scale)
                        - ((68 * scale * 1.05 * 1.05 * 1.10 * 1.15 * 1.08 * 1.05 * 1.03 * 0.03) / 2)
                        + (height * 0.015)
                        + (height * 0.02)
                        + (height * 0.05)
                        - (height * 0.02)
                        - (height * 0.045)
                        - (height * 0.03)
                        - (height * 0.015)
                        - (height * 0.015),
                    width: 68 * scale * 1.05 * 1.05 * 1.10 * 1.15 * 1.08 * 1.05 * 1.03 * 1.03,
                    height: 68 * scale * 1.05 * 1.05 * 1.10 * 1.15 * 1.08 * 1.05 * 1.03 * 1.03,
                    child: ClipOval(
                      child: widget.coverImageUrl.trim().isEmpty
                          ? Container(
                              color: const Color(0xFF28104A),
                              child: const Icon(
                                Icons.graphic_eq,
                                color: Colors.white,
                                size: 30,
                              ),
                            )
                          : Image.network(
                              widget.coverImageUrl,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => Container(
                                color: const Color(0xFF28104A),
                                child: const Icon(
                                  Icons.graphic_eq,
                                  color: Colors.white,
                                  size: 30,
                                ),
                              ),
                            ),
                    ),
                  ),
                  Image.asset(
                    'assets/room_frames/home_screen_floating_window.png',
                    fit: BoxFit.fill,
                    alignment: Alignment.center,
                  ),
                  // X center measured from the supplied 523x337 PNG:
                  // approx (438, 194). Center a 52px soft-tap target exactly there.
                  // This corrects the previous hit area, which sat too far left/down.
                  Positioned(
                    left: (438 * assetScale) - 26,
                    top: (194 * assetScale) - 26,
                    width: 52,
                    height: 52,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onExit,
                      child: const SizedBox.expand(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    });
  }
}

class EventsScreen extends StatelessWidget {
  const EventsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF180526),
            Color(0xFF39085A),
            Color(0xFF10051D),
          ],
        ),
      ),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.event,
              size: 70,
              color: Color(0xFFFFD45C),
            ),
            SizedBox(height: 16),
            Text(
              'MINDO EVENTS',
              style: TextStyle(
                color: Color(0xFFFFD45C),
                fontSize: 24,
                fontWeight: FontWeight.bold,
              ),
            ),
            SizedBox(height: 8),
            Text(
              'Events coming soon',
              style: TextStyle(
                color: Colors.white70,
                fontSize: 15,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ROOMS

class MessagesScreen extends StatelessWidget {
  const MessagesScreen({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xFF18052D),
            Color(0xFF390A55),
            Color(0xFF10021F),
          ],
        ),
      ),
      child: const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.forum_rounded,
              color: Color(0xFFFFD45C),
              size: 72,
            ),
            SizedBox(height: 16),
            Text(
              'MINDO MESSAGES',
              style: TextStyle(
                color: Color(0xFFFFD45C),
                fontSize: 24,
                fontWeight: FontWeight.bold,
              ),
            ),
            SizedBox(height: 8),
            Text(
              'Your conversations will appear here',
              style: TextStyle(color: Colors.white70),
            ),
          ],
        ),
      ),
    );
  }
}

class RoomsScreen
    extends StatefulWidget {
  final String token;

  const RoomsScreen({
    super.key,
    required this.token,
  });

  @override
  State<RoomsScreen> createState() =>
      _RoomsScreenState();
}

class _RoomsScreenState extends State<RoomsScreen> {
  // Keep the last successful Home data available when the minimized-room
  // HomeScreen is opened. This prevents a second full-screen spinner while
  // the background refresh runs.
  static String? _homeCacheToken;
  static List<dynamic>? _cachedRooms;
  static List<dynamic>? _cachedFollowedRooms;
  static List<dynamic>? _cachedLatestRooms;
  static Map<String, dynamic>? _cachedMyRoom;
  static String _cachedAccountCountry = '';

  List<dynamic> rooms = [];
  List<dynamic> followedRooms = [];
  List<dynamic> latestRooms = [];
  Map<String, dynamic>? myRoom;
  int _mineTab = 0;
  bool loading = true;
  bool _mineDataLoading = true;
  bool _myRoomLoadSucceeded = false;
  String _accountCountry = '';
  String _selectedCountry = 'All';
  String _searchQuery = '';
  int _selectedTab = 0;
  int _bannerIndex = 0;
  final PageController _bannerController = PageController();

  @override
  void initState() {
    super.initState();
    final hasHomeCache = _homeCacheToken == widget.token && _cachedRooms != null;
    if (hasHomeCache) {
      rooms = List<dynamic>.from(_cachedRooms!);
      followedRooms = List<dynamic>.from(_cachedFollowedRooms ?? const []);
      latestRooms = List<dynamic>.from(_cachedLatestRooms ?? const []);
      myRoom = _cachedMyRoom == null ? null : Map<String, dynamic>.from(_cachedMyRoom!);
      _myRoomLoadSucceeded = _cachedMyRoom != null;
      _accountCountry = _cachedAccountCountry;
      loading = false;
      _mineDataLoading = false;
    }
    // Refresh cached data silently on minimize; show the initial loader only
    // on a genuinely cold HomeScreen with no previously loaded room list.
    loadRooms(showLoading: !hasHomeCache);
    loadMineData(showLoading: !hasHomeCache);
  }

  void _recordRoomVisitInBackground(String roomId, String label) {
    // Room navigation should not wait for analytics/history and Mine refresh.
    unawaited(
      api.recordRoomVisit(widget.token, roomId).then<void>((_) async {
        if (mounted) await loadMineData();
      }).catchError((Object error) {
        debugPrint('$label visit history save failed: $error');
      }),
    );
  }

  // Called by the main bottom navigation when Rooms is tapped again.
  void showPopularHome() {
    if (!mounted) return;
    setState(() {
      _selectedTab = 0;
      _selectedCountry = 'All';
      _mineTab = 0;
      _searchQuery = '';
    });
  }

  Future<void> loadMineData({bool showLoading = true}) async {
    if (mounted && showLoading) setState(() => _mineDataLoading = true);

    // Load each Mine section independently. A failure in Follow must not
    // prevent My Room or Latest from being refreshed (and vice versa).
    final results = await Future.wait([
      api.getMyRoom(widget.token).then<dynamic>((value) => value).catchError((error) {
        debugPrint('My Room load failed: $error');
        return '__MINDO_MY_ROOM_LOAD_FAILED__';
      }),
      api.getFollowedRooms(widget.token).then<dynamic>((value) => value).catchError((error) {
        debugPrint('Followed rooms load failed: $error');
        return <dynamic>[];
      }),
      api.getLatestRooms(widget.token).then<dynamic>((value) => value).catchError((error) {
        debugPrint('Latest rooms load failed: $error');
        return <dynamic>[];
      }),
      api.me(widget.token).then<dynamic>((value) => value).catchError((error) {
        debugPrint('Current profile country load failed: $error');
        return <String, dynamic>{};
      }),
    ]);

    if (!mounted) return;
    setState(() {
      _myRoomLoadSucceeded = results[0] != '__MINDO_MY_ROOM_LOAD_FAILED__';
      if (_myRoomLoadSucceeded) {
        myRoom = results[0] is Map ? Map<String, dynamic>.from(results[0] as Map) : null;
      }
      followedRooms = results[1] as List<dynamic>;
      latestRooms = results[2] as List<dynamic>;
      final profile = results[3] is Map ? Map<String, dynamic>.from(results[3] as Map) : <String, dynamic>{};
      _accountCountry = (profile['country'] ?? profile['user']?['country'] ?? myRoom?['owner_country'] ?? '').toString().trim();
      _mineDataLoading = false;
      _homeCacheToken = widget.token;
      _cachedFollowedRooms = List<dynamic>.from(followedRooms);
      _cachedLatestRooms = List<dynamic>.from(latestRooms);
      _cachedMyRoom = myRoom == null ? null : Map<String, dynamic>.from(myRoom!);
      _cachedAccountCountry = _accountCountry;
    });
  }

  Future<void> loadRooms({bool showLoading = true}) async {
    if (mounted && showLoading) {
      setState(() {
        loading = true;
      });
    }

    try {
      final result =
          await api.getRooms(
        widget.token,
      );

      if (mounted) {
        setState(() {
          rooms = result;
          _homeCacheToken = widget.token;
          _cachedRooms = List<dynamic>.from(rooms);
        });
      }
    } catch (e) {
      if (mounted) {
        showMessage(
          e.toString().replaceFirst(
                'Exception: ',
                '',
              ),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  Future<void> createRoom() async {
    final controller =
        TextEditingController();

      XFile? selectedCover;
      
    final name = await showDialog<String>(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: const Text('Create Voice Room'),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircleAvatar(
                    radius: 38,
                    backgroundColor: Colors.deepPurple,
                    child: selectedCover == null
                        ? const Icon(
                            Icons.mic,
                            color: Colors.white,
                            size: 38,
                          )
                        : ClipOval(
                            child: Image.file(
                              File(selectedCover!.path),
                              width: 76,
                              height: 76,
                              fit: BoxFit.cover,
                            ),
                          ),
                  ),
                  const SizedBox(height: 12),
                  OutlinedButton.icon(
                    onPressed: () async {
                      final image =
                          await ImagePicker().pickImage(
                        source: ImageSource.gallery,
                        imageQuality: 80,
                      );

                      if (image != null && context.mounted) {
                        final croppedImage =
                            await _cropMindoDpSquare(context, image);
                        if (croppedImage == null || !context.mounted) return;
                        setDialogState(() {
                          selectedCover = croppedImage;
                        });
                      }
                    },
                    icon: const Icon(
                      Icons.photo_library_outlined,
                    ),
                    label: const Text('Choose Room Cover'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: controller,
                    autofocus: true,
                    decoration: const InputDecoration(
                      labelText: 'Room name',
                      hintText: 'Example: Friends Chat',
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  onPressed: () {
                    Navigator.pop(
                      context,
                      controller.text.trim(),
                    );
                  },
                  child: const Text('Create'),
                ),
              ],
            );
          },
        );
      },
    );


if (name == null || name.trim().isEmpty) return;

try {
  String? coverImageUrl;

  if (selectedCover != null) {
    coverImageUrl = await uploadRoomCoverToCloudinary(
      selectedCover!.path,
    );

    if (coverImageUrl == null) {
      throw Exception('Room cover upload failed');
    }
  }

  await api.createRoom(
    widget.token,
    name!,
    coverImageUrl: coverImageUrl,
  );

  await loadRooms();
  await loadMineData();

      if (mounted) {
        showMessage(
          'Room created',
        );
      }
    } catch (e) {
      showMessage(
        e.toString().replaceFirst(
              'Exception: ',
              '',
            ),
      );
    }
  }

  void showMessage(
    String message,
  ) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(
      SnackBar(
        content: Text(message),
      ),
    );
  }

  String _roomCountry(Map<String, dynamic> room) =>
      (room['owner_country'] ?? room['country'] ?? room['owner_location'] ?? '').toString().trim();

  int _roomMembers(Map<String, dynamic> room) {
    for (final key in ['member_count', 'members_count', 'online_count', 'current_users']) {
      final value = int.tryParse(room[key]?.toString() ?? '');
      if (value != null) return value;
    }
    return 0;
  }

  int _roomCoins(Map<String, dynamic> room) {
    for (final key in ['total_coins', 'coins_sent', 'coin_count', 'today_coins']) {
      final value = int.tryParse(room[key]?.toString() ?? '');
      if (value != null) return value;
    }
    return 0;
  }

  String _flag(String country) {
    const isoCodes = <String, String>{
      "Afghanistan": "AF",
      "Albania": "AL",
      "Algeria": "DZ",
      "American Samoa": "AS",
      "Andorra": "AD",
      "Angola": "AO",
      "Anguilla": "AI",
      "Antarctica": "AQ",
      "Antigua and Barbuda": "AG",
      "Argentina": "AR",
      "Armenia": "AM",
      "Aruba": "AW",
      "Australia": "AU",
      "Austria": "AT",
      "Azerbaijan": "AZ",
      "Bahamas": "BS",
      "Bahrain": "BH",
      "Bangladesh": "BD",
      "Barbados": "BB",
      "Belarus": "BY",
      "Belgium": "BE",
      "Belize": "BZ",
      "Benin": "BJ",
      "Bermuda": "BM",
      "Bhutan": "BT",
      "Bolivia": "BO",
      "Bolivia, Plurinational State of": "BO",
      "Bonaire, Sint Eustatius and Saba": "BQ",
      "Bosnia and Herzegovina": "BA",
      "Botswana": "BW",
      "Bouvet Island": "BV",
      "Brazil": "BR",
      "British Indian Ocean Territory": "IO",
      "Brunei": "BN",
      "Brunei Darussalam": "BN",
      "Bulgaria": "BG",
      "Burkina Faso": "BF",
      "Burundi": "BI",
      "Cabo Verde": "CV",
      "Cambodia": "KH",
      "Cameroon": "CM",
      "Canada": "CA",
      "Cayman Islands": "KY",
      "Central African Republic": "CF",
      "Chad": "TD",
      "Chile": "CL",
      "China": "CN",
      "Christmas Island": "CX",
      "Cocos (Keeling) Islands": "CC",
      "Colombia": "CO",
      "Comoros": "KM",
      "Congo": "CG",
      "Congo, The Democratic Republic of the": "CD",
      "Cook Islands": "CK",
      "Costa Rica": "CR",
      "Croatia": "HR",
      "Cuba": "CU",
      "Curaçao": "CW",
      "Cyprus": "CY",
      "Czechia": "CZ",
      "Côte d'Ivoire": "CI",
      "Denmark": "DK",
      "Djibouti": "DJ",
      "Dominica": "DM",
      "Dominican Republic": "DO",
      "Ecuador": "EC",
      "Egypt": "EG",
      "El Salvador": "SV",
      "Equatorial Guinea": "GQ",
      "Eritrea": "ER",
      "Estonia": "EE",
      "Eswatini": "SZ",
      "Ethiopia": "ET",
      "Falkland Islands (Malvinas)": "FK",
      "Faroe Islands": "FO",
      "Fiji": "FJ",
      "Finland": "FI",
      "France": "FR",
      "French Guiana": "GF",
      "French Polynesia": "PF",
      "French Southern Territories": "TF",
      "Gabon": "GA",
      "Gambia": "GM",
      "Georgia": "GE",
      "Germany": "DE",
      "Ghana": "GH",
      "Gibraltar": "GI",
      "Greece": "GR",
      "Greenland": "GL",
      "Grenada": "GD",
      "Guadeloupe": "GP",
      "Guam": "GU",
      "Guatemala": "GT",
      "Guernsey": "GG",
      "Guinea": "GN",
      "Guinea-Bissau": "GW",
      "Guyana": "GY",
      "Haiti": "HT",
      "Heard Island and McDonald Islands": "HM",
      "Holy See (Vatican City State)": "VA",
      "Honduras": "HN",
      "Hong Kong": "HK",
      "Hungary": "HU",
      "Iceland": "IS",
      "India": "IN",
      "Indonesia": "ID",
      "Iran": "IR",
      "Iran, Islamic Republic of": "IR",
      "Iraq": "IQ",
      "Ireland": "IE",
      "Isle of Man": "IM",
      "Israel": "IL",
      "Italy": "IT",
      "Jamaica": "JM",
      "Japan": "JP",
      "Jersey": "JE",
      "Jordan": "JO",
      "Kazakhstan": "KZ",
      "Kenya": "KE",
      "Kiribati": "KI",
      "Korea, Democratic People's Republic of": "KP",
      "Korea, Republic of": "KR",
      "Kosovo": "XK",
      "Kuwait": "KW",
      "Kyrgyzstan": "KG",
      "Lao People's Democratic Republic": "LA",
      "Laos": "LA",
      "Latvia": "LV",
      "Lebanon": "LB",
      "Lesotho": "LS",
      "Liberia": "LR",
      "Libya": "LY",
      "Liechtenstein": "LI",
      "Lithuania": "LT",
      "Luxembourg": "LU",
      "Macao": "MO",
      "Madagascar": "MG",
      "Malawi": "MW",
      "Malaysia": "MY",
      "Maldives": "MV",
      "Mali": "ML",
      "Malta": "MT",
      "Marshall Islands": "MH",
      "Martinique": "MQ",
      "Mauritania": "MR",
      "Mauritius": "MU",
      "Mayotte": "YT",
      "Mexico": "MX",
      "Micronesia, Federated States of": "FM",
      "Moldova": "MD",
      "Moldova, Republic of": "MD",
      "Monaco": "MC",
      "Mongolia": "MN",
      "Montenegro": "ME",
      "Montserrat": "MS",
      "Morocco": "MA",
      "Mozambique": "MZ",
      "Myanmar": "MM",
      "Namibia": "NA",
      "Nauru": "NR",
      "Nepal": "NP",
      "Netherlands": "NL",
      "New Caledonia": "NC",
      "New Zealand": "NZ",
      "Nicaragua": "NI",
      "Niger": "NE",
      "Nigeria": "NG",
      "Niue": "NU",
      "Norfolk Island": "NF",
      "North Korea": "KP",
      "North Macedonia": "MK",
      "Northern Mariana Islands": "MP",
      "Norway": "NO",
      "Oman": "OM",
      "Pakistan": "PK",
      "Palau": "PW",
      "Palestine": "PS",
      "Palestine, State of": "PS",
      "Panama": "PA",
      "Papua New Guinea": "PG",
      "Paraguay": "PY",
      "Peru": "PE",
      "Philippines": "PH",
      "Pitcairn": "PN",
      "Poland": "PL",
      "Portugal": "PT",
      "Puerto Rico": "PR",
      "Qatar": "QA",
      "Romania": "RO",
      "Russia": "RU",
      "Russian Federation": "RU",
      "Rwanda": "RW",
      "Réunion": "RE",
      "Saint Barthélemy": "BL",
      "Saint Helena, Ascension and Tristan da Cunha": "SH",
      "Saint Kitts and Nevis": "KN",
      "Saint Lucia": "LC",
      "Saint Martin (French part)": "MF",
      "Saint Pierre and Miquelon": "PM",
      "Saint Vincent and the Grenadines": "VC",
      "Samoa": "WS",
      "San Marino": "SM",
      "Sao Tome and Principe": "ST",
      "Saudi Arabia": "SA",
      "Senegal": "SN",
      "Serbia": "RS",
      "Seychelles": "SC",
      "Sierra Leone": "SL",
      "Singapore": "SG",
      "Sint Maarten (Dutch part)": "SX",
      "Slovakia": "SK",
      "Slovenia": "SI",
      "Solomon Islands": "SB",
      "Somalia": "SO",
      "South Africa": "ZA",
      "South Georgia and the South Sandwich Islands": "GS",
      "South Korea": "KR",
      "South Sudan": "SS",
      "Spain": "ES",
      "Sri Lanka": "LK",
      "Sudan": "SD",
      "Suriname": "SR",
      "Svalbard and Jan Mayen": "SJ",
      "Sweden": "SE",
      "Switzerland": "CH",
      "Syria": "SY",
      "Syrian Arab Republic": "SY",
      "Taiwan": "TW",
      "Taiwan, Province of China": "TW",
      "Tajikistan": "TJ",
      "Tanzania": "TZ",
      "Tanzania, United Republic of": "TZ",
      "Thailand": "TH",
      "Timor-Leste": "TL",
      "Togo": "TG",
      "Tokelau": "TK",
      "Tonga": "TO",
      "Trinidad and Tobago": "TT",
      "Tunisia": "TN",
      "Turkey": "TR",
      "Turkmenistan": "TM",
      "Turks and Caicos Islands": "TC",
      "Tuvalu": "TV",
      "Türkiye": "TR",
      "UAE": "AE",
      "UK": "GB",
      "USA": "US",
      "Uganda": "UG",
      "Ukraine": "UA",
      "United Arab Emirates": "AE",
      "United Kingdom": "GB",
      "United States": "US",
      "United States Minor Outlying Islands": "UM",
      "United States of America": "US",
      "Uruguay": "UY",
      "Uzbekistan": "UZ",
      "Vanuatu": "VU",
      "Venezuela, Bolivarian Republic of": "VE",
      "Viet Nam": "VN",
      "Vietnam": "VN",
      "Virgin Islands, British": "VG",
      "Virgin Islands, U.S.": "VI",
      "Wallis and Futuna": "WF",
      "Western Sahara": "EH",
      "Yemen": "YE",
      "Zambia": "ZM",
      "Zimbabwe": "ZW",
      "Åland Islands": "AX"
    };
    final raw = country.trim();
    final code = (raw.length == 2 && RegExp(r'^[A-Za-z]{2}$').hasMatch(raw))
        ? raw.toUpperCase()
        : isoCodes[raw];
    if (code == null || code.length != 2) return '🌍';
    return String.fromCharCodes(code.codeUnits.map((unit) => 0x1F1E6 + unit - 65));
  }


  String _countryFlag(String country) => _flag(country);

  Future<void> _openSearch() async {
    final controller = TextEditingController(text: _searchQuery);
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF241332),
        title: const Text('Search Rooms', style: TextStyle(color: Colors.white)),
        content: TextField(
          controller: controller,
          autofocus: true,
          style: const TextStyle(color: Colors.white),
          decoration: InputDecoration(
            hintText: 'Enter room name or ID',
            hintStyle: const TextStyle(color: Colors.white54),
            enabledBorder: const UnderlineInputBorder(
              borderSide: BorderSide(color: Color(0xFFFFD76A)),
            ),
            focusedBorder: const UnderlineInputBorder(
              borderSide: BorderSide(color: Color(0xFFFFD76A), width: 2),
            ),
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('Search'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || result == null) return;
    setState(() {
      _searchQuery = result.trim().toLowerCase();
      _selectedTab = 0;
    });
  }

  void _openRanking() {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => GlobalWealthRankingScreen(token: widget.token),
      ),
    );
  }

  Future<void> _openCountryPicker() async {
    // Show a complete country list even when a country has no rooms yet.
    // Also retain any additional country names returned by the server.
    const allCountries = <String>[
      'Afghanistan', 'Albania', 'Algeria', 'Andorra', 'Angola',
      'Antigua and Barbuda', 'Argentina', 'Armenia', 'Australia', 'Austria',
      'Azerbaijan', 'Bahamas', 'Bahrain', 'Bangladesh', 'Barbados',
      'Belarus', 'Belgium', 'Belize', 'Benin', 'Bhutan', 'Bolivia',
      'Bosnia and Herzegovina', 'Botswana', 'Brazil', 'Brunei', 'Bulgaria',
      'Burkina Faso', 'Burundi', 'Cabo Verde', 'Cambodia', 'Cameroon',
      'Canada', 'Central African Republic', 'Chad', 'Chile', 'China',
      'Colombia', 'Comoros', 'Congo', 'Costa Rica', 'Cote d\'Ivoire',
      'Croatia', 'Cuba', 'Cyprus', 'Czechia', 'Democratic Republic of the Congo',
      'Denmark', 'Djibouti', 'Dominica', 'Dominican Republic', 'Ecuador',
      'Egypt', 'El Salvador', 'Equatorial Guinea', 'Eritrea', 'Estonia',
      'Eswatini', 'Ethiopia', 'Fiji', 'Finland', 'France', 'Gabon',
      'Gambia', 'Georgia', 'Germany', 'Ghana', 'Greece', 'Grenada',
      'Guatemala', 'Guinea', 'Guinea-Bissau', 'Guyana', 'Haiti', 'Honduras',
      'Hungary', 'Iceland', 'India', 'Indonesia', 'Iran', 'Iraq', 'Ireland',
      'Israel', 'Italy', 'Jamaica', 'Japan', 'Jordan', 'Kazakhstan', 'Kenya',
      'Kiribati', 'Kuwait', 'Kyrgyzstan', 'Laos', 'Latvia', 'Lebanon',
      'Lesotho', 'Liberia', 'Libya', 'Liechtenstein', 'Lithuania',
      'Luxembourg', 'Madagascar', 'Malawi', 'Malaysia', 'Maldives', 'Mali',
      'Malta', 'Marshall Islands', 'Mauritania', 'Mauritius', 'Mexico',
      'Micronesia', 'Moldova', 'Monaco', 'Mongolia', 'Montenegro', 'Morocco',
      'Mozambique', 'Myanmar', 'Namibia', 'Nauru', 'Nepal', 'Netherlands',
      'New Zealand', 'Nicaragua', 'Niger', 'Nigeria', 'North Korea',
      'North Macedonia', 'Norway', 'Oman', 'Pakistan', 'Palau', 'Palestine',
      'Panama', 'Papua New Guinea', 'Paraguay', 'Peru', 'Philippines',
      'Poland', 'Portugal', 'Qatar', 'Romania', 'Russia', 'Rwanda',
      'Saint Kitts and Nevis', 'Saint Lucia',
      'Saint Vincent and the Grenadines', 'Samoa', 'San Marino',
      'Sao Tome and Principe', 'Saudi Arabia', 'Senegal', 'Serbia',
      'Seychelles', 'Sierra Leone', 'Singapore', 'Slovakia', 'Slovenia',
      'Solomon Islands', 'Somalia', 'South Africa', 'South Korea',
      'South Sudan', 'Spain', 'Sri Lanka', 'Sudan', 'Suriname', 'Sweden',
      'Switzerland', 'Syria', 'Taiwan', 'Tajikistan', 'Tanzania', 'Thailand',
      'Timor-Leste', 'Togo', 'Tonga', 'Trinidad and Tobago', 'Tunisia',
      'Turkey', 'Turkmenistan', 'Tuvalu', 'Uganda', 'Ukraine',
      'United Arab Emirates', 'United Kingdom', 'United States', 'Uruguay',
      'Uzbekistan', 'Vanuatu', 'Vatican City', 'Venezuela', 'Vietnam',
      'Yemen', 'Zambia', 'Zimbabwe',
    ];
    final countrySet = <String>{...allCountries};
    for (final item in rooms) {
      if (item is Map) {
        final value = _roomCountry(Map<String, dynamic>.from(item));
        if (value.isNotEmpty) countrySet.add(value);
      }
    }
    final countries = countrySet.toList()..sort();
    final selected = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: const Color(0xFF241332),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (sheetContext) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const Padding(
              padding: EdgeInsets.fromLTRB(18, 18, 18, 10),
              child: Text(
                'Explore by Country',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.public, color: Color(0xFFFFD76A)),
              title: const Text('All Country', style: TextStyle(color: Colors.white)),
              trailing: _selectedCountry == 'All'
                  ? const Icon(Icons.check, color: Color(0xFFFFD76A))
                  : null,
              onTap: () => Navigator.pop(sheetContext, 'All'),
            ),
            ...countries.map((country) => ListTile(
              leading: Text(_countryFlag(country), style: const TextStyle(fontSize: 20)),
              title: Text(country, style: const TextStyle(color: Colors.white)),
              trailing: _selectedCountry == country
                  ? const Icon(Icons.check, color: Color(0xFFFFD76A))
                  : null,
              onTap: () => Navigator.pop(sheetContext, country),
            )),
          ],
        ),
      ),
    );
    if (!mounted || selected == null) return;
    setState(() {
      _selectedCountry = selected;
      _selectedTab = 0;
    });
  }

  Widget _bannerCard(int index) {
    const titles = ['Welcome to MINDO', 'Discover Popular Rooms', 'Connect with Friends'];
    const subtitles = [
      'Your voice, your community',
      'Join rooms loved by the community',
      'Meet people and enjoy live conversations',
    ];
    const icons = [Icons.graphic_eq_rounded, Icons.public_rounded, Icons.people_alt_rounded];
    const gradients = [
      [Color(0xFF6D238F), Color(0xFF241044)],
      [Color(0xFFB34B83), Color(0xFF35105D)],
      [Color(0xFF235A83), Color(0xFF241044)],
    ];
    final i = index.clamp(0, 2).toInt();
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: gradients[i],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFFFD76A).withOpacity(.65)),
        boxShadow: [
          BoxShadow(color: gradients[i][0].withOpacity(.3), blurRadius: 12),
        ],
      ),
      child: Row(
        children: [
          Icon(icons[i], color: const Color(0xFFFFD76A), size: 42),
          const SizedBox(width: 15),
          Expanded(
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(titles[i], style: const TextStyle(
                  color: Colors.white, fontSize: 17, fontWeight: FontWeight.w900,
                )),
                const SizedBox(height: 5),
                Text(subtitles[i], maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _mineRoomTile(Map<String, dynamic> room) {
    final cover = (room['cover_image_url'] ?? '').toString();
    final name = (room['name'] ?? 'Voice Room').toString();
    final internalRoomId = (room['id'] ?? '').toString();
    final publicRoomId = (room['owner_public_uid'] ?? room['public_uid'] ?? '').toString();
    final country = (room['owner_country'] ?? room['country'] ?? '').toString();
    final avatar = (room['owner_avatar_url'] ?? room['avatar_url'] ?? '').toString();
    return GestureDetector(
      onTap: () async {
        if (!mounted) return;
        _recordRoomVisitInBackground(internalRoomId, 'My room');
        await Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(
          token: widget.token, roomId: internalRoomId,
          ownerPublicUid: (room['owner_public_uid'] ?? '').toString(),
          roomName: name, coverImageUrl: cover.isEmpty ? null : cover,
          seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10,
        )));
      },
      child: Container(
        height: 130,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0xFFFFD76A), width: 1.3),
          gradient: const LinearGradient(colors: [Color(0xFF42105D), Color(0xFF1D0B30)]),
          boxShadow: [BoxShadow(color: const Color(0xFFE83EAD).withOpacity(.22), blurRadius: 15)],
        ),
        child: Row(children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(15),
            child: SizedBox(
              width: 106, height: 106,
              child: avatar.isNotEmpty
                  ? Image.network(avatar, fit: BoxFit.cover, errorBuilder: (_, __, ___) => cover.isNotEmpty ? Image.network(cover, fit: BoxFit.cover) : _roomCoverFallback())
                  : (cover.isNotEmpty ? Image.network(cover, fit: BoxFit.cover, errorBuilder: (_, __, ___) => _roomCoverFallback()) : _roomCoverFallback()),
            ),
          ),
          const SizedBox(width: 13),
          Expanded(child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w900)),
              const SizedBox(height: 8),
              Text('ID: ${publicRoomId.isNotEmpty ? publicRoomId : '------'}', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFFFFE08A), fontSize: 13, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text(_countryFlag(country), style: const TextStyle(fontSize: 19)),
            ],
          )),
          const SizedBox(width: 5),
          const Icon(Icons.open_in_new_rounded, color: Color(0xFFFFD76A), size: 21),
        ]),
      ),
    );
  }

  Widget _mineRoomList(List<dynamic> list, String emptyText) {
    if (list.isEmpty) return Center(child: Text(emptyText, style: const TextStyle(color: Colors.white60, fontSize: 15)));
    return ListView.builder(padding: const EdgeInsets.only(top: 12, bottom: 90), itemCount: list.length, itemBuilder: (_, i) {
      final room = Map<String, dynamic>.from(list[i] as Map);
      final cover = (room['cover_image_url'] ?? '').toString();
      final name = (room['name'] ?? 'Voice Room').toString();
      final internalId = (room['id'] ?? '').toString();
      final displayId = (room['owner_public_uid'] ?? room['public_uid'] ?? room['room_public_uid'] ?? '').toString();
      return GestureDetector(onTap: () async {
        if (!mounted) return;
        _recordRoomVisitInBackground(internalId, 'Room');
        await Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(token: widget.token, roomId: internalId, ownerPublicUid: (room['owner_public_uid'] ?? '').toString(), roomName: name, coverImageUrl: cover.isEmpty ? null : cover, seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10)));
      }, child: Container(margin: const EdgeInsets.only(bottom: 10), padding: const EdgeInsets.all(9), decoration: BoxDecoration(color: const Color(0xFF241332), borderRadius: BorderRadius.circular(17), border: Border.all(color: const Color(0xFF8B4AB2).withOpacity(.65))), child: Row(children: [
        ClipRRect(borderRadius: BorderRadius.circular(12), child: cover.isEmpty ? SizedBox(width: 72, height: 72, child: _roomCoverFallback()) : Image.network(cover, width: 72, height: 72, fit: BoxFit.cover, errorBuilder: (_, __, ___) => SizedBox(width: 72, height: 72, child: _roomCoverFallback()))),
        const SizedBox(width: 12), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14)), const SizedBox(height: 5), Text('ID: ${displayId.isEmpty ? '—' : displayId}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white60, fontSize: 11))])),
        const Icon(Icons.arrow_forward_ios_rounded, color: Color(0xFFFFD76A), size: 16),
      ])));
    });
  }

  String _homeRoomFrameAsset(int rank) {
    if (rank == 1) return 'assets/room_frames/MINDO_TOP1_FRAME_CLEAN.png';
    if (rank == 2) return 'assets/room_frames/MINDO_TOP2_FRAME_CLEAN.png';
    if (rank == 3) return 'assets/room_frames/MINDO_TOP3_FRAME_CLEAN.png';
    return 'assets/room_frames/MINDO_ROYAL_FRAME_CLEAN.png';
  }

  Widget _roomCard(Map<String, dynamic> room, int rank) {
    final cover = room['cover_image_url']?.toString() ?? '';
    final name = (room['name'] ?? 'Voice Room').toString();
    final country = _roomCountry(room);
    final countryFlag = (room['country_flag']?.toString().trim().isNotEmpty == true)
        ? room['country_flag'].toString().trim()
        : _flag('${room['owner_country_code'] ?? room['country_code'] ?? country}');
    final id = room['id']?.toString() ?? '';
    final ownerUid = room['owner_public_uid']?.toString() ?? '';
    final frameAsset = _homeRoomFrameAsset(rank);

    return GestureDetector(
      onTap: () async {
        if (!mounted) return;
        _recordRoomVisitInBackground(id, 'Popular room');
        await Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(
          token: widget.token,
          roomId: id,
          ownerPublicUid: ownerUid,
          roomName: name,
          coverImageUrl: cover.isEmpty ? null : cover,
          seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10,
        )));
      },
      child: Column(
        children: [
          // The framed cover is now image-only: no room name, flag or member count on it.
          Expanded(
            child: AspectRatio(
              aspectRatio: 1,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(9),
                      child: cover.isNotEmpty
                          ? Image.network(
                              cover,
                              fit: BoxFit.cover,
                              errorBuilder: (_, __, ___) => _roomCoverFallback(),
                            )
                          : _roomCoverFallback(),
                    ),
                  ),
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Transform.scale(
                        scaleX: 1.12,
                        scaleY: 1.04,
                        child: Image.asset(
                          frameAsset,
                          fit: BoxFit.fill,
                          errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          // Keep the title strip at a fixed one-line height so long room
          // names can scroll horizontally without reducing the cover area.
          const SizedBox(height: 0),
          SizedBox(
            width: double.infinity,
            height: 27,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 7),
              color: Colors.black,
              alignment: Alignment.center,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  if (countryFlag.isNotEmpty) ...[
                    Text(countryFlag, maxLines: 1, style: const TextStyle(fontSize: 17, height: 1.0)),
                    const SizedBox(width: 7),
                  ],
                  Expanded(
                    child: ClipRect(
                      child: RoomCoverMarqueeRainbowText(
                        text: name,
                        fontSize: 15,
                        fontWeight: FontWeight.w900,
                        rainbowDuration: const Duration(seconds: 3),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _uniqueRankBadge(int rank) {
    final colors = rank == 1
        ? const [Color(0xFFFFF1A8), Color(0xFFFFC928), Color(0xFF9B5B00)]
        : rank == 2
            ? const [Color(0xFFF4FBFF), Color(0xFFB8DDF4), Color(0xFF547FA8)]
            : const [Color(0xFFFFE5CE), Color(0xFFD99A68), Color(0xFF87451F)];
    final crownColor = rank == 1
        ? const Color(0xFF7A4300)
        : rank == 2
            ? const Color(0xFF294D70)
            : const Color(0xFF663315);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: colors),
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(14)),
        border: Border.all(color: Colors.white.withOpacity(.9), width: 1.1),
        boxShadow: [
          BoxShadow(color: colors.first.withOpacity(.58), blurRadius: 13, spreadRadius: 1),
          BoxShadow(color: Colors.black.withOpacity(.22), blurRadius: 4, offset: const Offset(0, 2)),
        ],
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(Icons.auto_awesome, size: 11, color: crownColor.withOpacity(.8)),
        const SizedBox(width: 5),
        Text('👑', style: const TextStyle(fontSize: 16, height: 1.0)),
        const SizedBox(width: 5),
        Text('TOP $rank', style: TextStyle(color: crownColor, fontWeight: FontWeight.w900, fontSize: 11, letterSpacing: .8, shadows: const [Shadow(color: Colors.white70, blurRadius: 2)])),
        const SizedBox(width: 5),
        Icon(Icons.auto_awesome, size: 11, color: crownColor.withOpacity(.8)),
      ]),
    );
  }

  Widget _roomCoverFallback() => Container(
    color: const Color(0xFF28103D),
    child: const Center(child: Icon(Icons.mic_rounded, color: Color(0xFFFFD76A), size: 42)),
  );

  @override
  Widget build(BuildContext context) {
    final sortedRooms = [...rooms];
    sortedRooms.sort((a, b) => _roomCoins(Map<String, dynamic>.from(b as Map)).compareTo(_roomCoins(Map<String, dynamic>.from(a as Map))));
    var visibleRooms = sortedRooms.map((r) => Map<String, dynamic>.from(r as Map)).toList();
    if (_selectedCountry != 'All') visibleRooms = visibleRooms.where((r) => _roomCountry(r) == _selectedCountry).toList();
    if (_searchQuery.isNotEmpty) visibleRooms = visibleRooms.where((r) => '${r['name']} ${r['id']}'.toLowerCase().contains(_searchQuery)).toList();

    return Scaffold(
      backgroundColor: const Color(0xFF10051F),
      body: RefreshIndicator(
        onRefresh: () async { await loadRooms(); await loadMineData(); },
        color: const Color(0xFFFFD76A),
        child: loading
          ? const Center(child: CircularProgressIndicator(color: Color(0xFFFFD76A)))
          : CustomScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverPersistentHeader(
                  pinned: true,
                  delegate: _RoomsPinnedHeaderDelegate(
                    extent: MediaQuery.of(context).padding.top + 95,
                    child: Container(
                      // Opaque backing prevents scrolling room cards from showing
                      // through the pinned header while the list moves underneath.
                      color: const Color(0xFF10051F),
                      padding: EdgeInsets.only(
                        top: MediaQuery.of(context).padding.top,
                        left: 14,
                        right: 14,
                      ),
                      child: SizedBox(
                        height: 95,
                        width: double.infinity,
                        child: LayoutBuilder(
                          builder: (context, headerConstraints) => Stack(
                            fit: StackFit.expand,
                            children: [
                              // Use the actual MINDO header artwork from assets.
                              Image.asset(
                                'assets/home_screen_top_header.png',
                                fit: BoxFit.fill,
                                errorBuilder: (context, error, stackTrace) {
                                  debugPrint('MINDO header asset failed to load: $error');
                                  return Container(
                                    decoration: BoxDecoration(
                                      gradient: const LinearGradient(
                                        colors: [
                                          Color(0xFF6B2600),
                                          Color(0xFFFFD84A),
                                          Color(0xFFFFA900),
                                          Color(0xFF6B2600),
                                        ],
                                      ),
                                      border: Border.all(
                                        color: const Color(0xFFFFE8A0),
                                        width: 2,
                                      ),
                                      borderRadius: BorderRadius.circular(18),
                                    ),
                                  );
                                },
                              ),
                              Positioned(
                                left: headerConstraints.maxWidth * .27,
                                right: headerConstraints.maxWidth * .25,
                                top: 0,
                                bottom: 0,
                                child: IgnorePointer(
                                  child: Center(
                                    child: Column(
                                      mainAxisSize: MainAxisSize.min,
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        // Crisp royal-blue branding with a clean white outline.
                                        // Stroke is painted first, then the solid blue text on top.
                                        Stack(
                                          alignment: Alignment.center,
                                          children: [
                                            Text(
                                              'MINDO',
                                              maxLines: 1,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 21,
                                                height: 1.0,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: 2.0,
                                                fontStyle: FontStyle.italic,
                                                foreground: Paint()
                                                  ..style = PaintingStyle.stroke
                                                  ..strokeWidth = 1.6
                                                  ..color = Colors.white,
                                              ),
                                            ),
                                            const Text(
                                              'MINDO',
                                              maxLines: 1,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 21,
                                                height: 1.0,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: 2.0,
                                                fontStyle: FontStyle.italic,
                                                color: Color(0xFF174BFF),
                                              ),
                                            ),
                                          ],
                                        ),
                                        SizedBox(height: 3),
                                        Stack(
                                          alignment: Alignment.center,
                                          children: [
                                            Text(
                                              'GROUP VOICE CHAT',
                                              maxLines: 1,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                height: 1.0,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: 1.15,
                                                foreground: Paint()
                                                  ..style = PaintingStyle.stroke
                                                  ..strokeWidth = 1.25
                                                  ..color = Colors.white,
                                              ),
                                            ),
                                            const Text(
                                              'GROUP VOICE CHAT',
                                              maxLines: 1,
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 9.5,
                                                height: 1.0,
                                                fontWeight: FontWeight.w900,
                                                letterSpacing: 1.15,
                                                color: Color(0xFF174BFF),
                                              ),
                                            ),
                                          ],
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              // Transparent hit areas preserve the existing actions
                              // printed on the header image.
                              Positioned(
                                left: 0,
                                top: 0,
                                bottom: 0,
                                width: headerConstraints.maxWidth * .30,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: () => setState(() {
                                    _selectedTab = 1;
                                  }),
                                ),
                              ),
                              Positioned(
                                left: headerConstraints.maxWidth * .72,
                                top: 0,
                                bottom: 0,
                                width: headerConstraints.maxWidth * .14,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _openSearch,
                                ),
                              ),
                              Positioned(
                                right: 0,
                                top: 0,
                                bottom: 0,
                                width: headerConstraints.maxWidth * .14,
                                child: GestureDetector(
                                  behavior: HitTestBehavior.opaque,
                                  onTap: _openRanking,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                SliverToBoxAdapter(
                  child: SafeArea(top: false, bottom: false, child: Padding(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 0),
                    child: SingleChildScrollView(
                  physics: const BouncingScrollPhysics(),
                  child: Column(children: [
                      if (_selectedTab == 0) ...[
                        SizedBox(height: 130, child: PageView.builder(controller: _bannerController, itemCount: 3, onPageChanged: (index) => setState(() => _bannerIndex = index), itemBuilder: (_, index) => _bannerCard(index))),
                        Row(mainAxisAlignment: MainAxisAlignment.center, children: List.generate(3, (index) => AnimatedContainer(duration: const Duration(milliseconds: 180), margin: const EdgeInsets.symmetric(horizontal: 3), width: _bannerIndex == index ? 18 : 6, height: 6, decoration: BoxDecoration(color: _bannerIndex == index ? const Color(0xFFFFD76A) : Colors.white38, borderRadius: BorderRadius.circular(5))))),
                        const SizedBox(height: 12),
                        Row(children: [
                          SizedBox(width: 118, child: _homeTabButton('Popular', 0)),
                          const SizedBox(width: 10),
                          Expanded(
                            child: InkWell(
                              onTap: () {
                                final country = _accountCountry.trim();
                                setState(() {
                                  _selectedTab = 0;
                                  _selectedCountry = country.isEmpty ? 'All' : country;
                                });
                              },
                              borderRadius: BorderRadius.circular(12),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 4),
                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                  Text(_flag(_accountCountry.isEmpty ? _selectedCountry : _accountCountry), style: const TextStyle(fontSize: 23)),
                                  const SizedBox(width: 7),
                                  Flexible(child: Text(
                                    _accountCountry.isEmpty ? (_selectedCountry == 'All' ? 'Your Country' : _selectedCountry) : _accountCountry,
                                    maxLines: 1, overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(color: Color(0xFFFFD76A), fontSize: 16, fontWeight: FontWeight.w900),
                                  )),
                                ]),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          InkWell(
                            onTap: _openCountryPicker,
                            borderRadius: BorderRadius.circular(12),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 11),
                              decoration: BoxDecoration(
                                color: const Color(0xFF28103D),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFFFD76A).withOpacity(.6)),
                              ),
                              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                                Icon(Icons.public, color: Color(0xFFFFD76A), size: 17),
                                SizedBox(width: 6),
                                Text('All Country', style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700)),
                                Icon(Icons.arrow_drop_down, color: Colors.white),
                              ]),
                            ),
                          ),
                        ]),
                        const SizedBox(height: 9),
                      ] else ...[
                        const SizedBox(height: 20),
                        Row(children: [const Expanded(child: Text('My Room', style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w900))), Icon(Icons.auto_awesome, color: Color(0xFFFFD76A))]),
                        const SizedBox(height: 12),
                        if (myRoom != null) _mineRoomTile(myRoom!) else Container(width: double.infinity, padding: const EdgeInsets.all(24), decoration: BoxDecoration(color: const Color(0xFF241332), borderRadius: BorderRadius.circular(18), border: Border.all(color: const Color(0xFFFFD76A).withOpacity(.5))), child: const Text('Create your room to see it here', textAlign: TextAlign.center, style: TextStyle(color: Colors.white70))),
                        const SizedBox(height: 10),
                        Row(children: [Expanded(child: _mineSubTab('Follow', 0, Icons.favorite_rounded)), const SizedBox(width: 9), Expanded(child: _mineSubTab('Latest', 1, Icons.history_rounded))]),
                        const SizedBox(height: 6),
                      ],
                    ]),
                  )),
                ),
                ),
                if (_selectedTab == 0) ...[
                  if (visibleRooms.isEmpty)
                    SliverFillRemaining(hasScrollBody: false, child: Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                      const Text('No rooms available in this country', style: TextStyle(color: Colors.white70)),
                      const SizedBox(height: 10),
                      TextButton.icon(
                        onPressed: () => setState(() => _selectedCountry = 'All'),
                        icon: const Icon(Icons.public, color: Color(0xFFFFD76A)),
                        label: const Text('Show Global Popular Rooms', style: TextStyle(color: Color(0xFFFFD76A), fontWeight: FontWeight.w800)),
                      ),
                    ])))
                  else
                    SliverPadding(padding: const EdgeInsets.fromLTRB(12, 0, 12, 18), sliver: SliverGrid(
                      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, crossAxisSpacing: 11, mainAxisSpacing: 11, childAspectRatio: 0.86),
                      delegate: SliverChildBuilderDelegate((context, index) => _roomCard(visibleRooms[index], sortedRooms.indexWhere((r) => (r as Map)['id']?.toString() == visibleRooms[index]['id']?.toString()) + 1), childCount: visibleRooms.length))),
                ],
                if (_selectedTab == 1)
                  SliverFillRemaining(hasScrollBody: true, child: Padding(padding: const EdgeInsets.fromLTRB(14, 0, 14, 18), child: Column(children: [
                    Expanded(child: _mineTab == 0 ? _mineRoomList(followedRooms, 'Followed rooms will appear here') : _mineRoomList(latestRooms, 'Recently visited rooms will appear here')),
                  ]))),
              ],
            ),
      ),
      floatingActionButton: _selectedTab == 0 && !_mineDataLoading && _myRoomLoadSucceeded && myRoom == null ? Container(
        decoration: BoxDecoration(shape: BoxShape.circle, gradient: const LinearGradient(colors: [Color(0xFFFFD76A), Color(0xFFE83EAD), Color(0xFF7927B5)]), boxShadow: [BoxShadow(color: const Color(0xFFE83EAD).withOpacity(.45), blurRadius: 18, spreadRadius: 2)]),
        child: FloatingActionButton(elevation: 0, backgroundColor: Colors.transparent, foregroundColor: Colors.white, onPressed: createRoom, child: const Icon(Icons.home_rounded, size: 30)),
      ) : null,
    );
  }

  Widget _mineSubTab(String label, int tab, IconData icon) => GestureDetector(onTap: () => setState(() => _mineTab = tab), child: AnimatedContainer(duration: const Duration(milliseconds: 180), height: 48, decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), gradient: _mineTab == tab ? const LinearGradient(colors: [Color(0xFFE83EAD), Color(0xFF7927B5)]) : null, color: _mineTab == tab ? null : const Color(0xFF241332), border: Border.all(color: _mineTab == tab ? const Color(0xFFFFD76A) : Colors.white12), boxShadow: _mineTab == tab ? [BoxShadow(color: const Color(0xFFE83EAD).withOpacity(.3), blurRadius: 12)] : []), child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [Icon(icon, color: Colors.white, size: 18), const SizedBox(width: 7), Text(label, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800))])));

  Widget _homeTabButton(String label, int tab) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => setState(() { _selectedTab = tab; if (tab == 0) _selectedCountry = 'All'; }),
      child: Container(
        height: 46,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: _selectedTab == tab
              ? const LinearGradient(colors: [Color(0xFFE83EAD), Color(0xFF7927B5)])
              : null,
          color: _selectedTab == tab ? null : const Color(0xFF241332),
          border: Border.all(
            color: _selectedTab == tab ? const Color(0xFFFFD76A) : Colors.white12,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: _selectedTab == tab ? Colors.white : Colors.white70,
            fontWeight: FontWeight.w800,
            fontSize: label == 'Mine' || label == 'Popular' ? 17 : 13,
          ),
        ),
      ),
  );

  Widget _headerAction(IconData icon, VoidCallback onTap, String tooltip) => Container(
    decoration: BoxDecoration(shape: BoxShape.circle, gradient: const LinearGradient(colors: [Color(0xFF8C2CC2), Color(0xFF32134C)]), border: Border.all(color: const Color(0xFFFFD76A), width: 1.2), boxShadow: [BoxShadow(color: const Color(0xFFE83EAD).withOpacity(.3), blurRadius: 9)]),
    child: IconButton(tooltip: tooltip, onPressed: onTap, icon: Icon(icon, color: const Color(0xFFFFE08A), size: 22)),
  );


  @override
  void dispose() {
    _bannerController.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
  }
}

class _RoomsPinnedHeaderDelegate extends SliverPersistentHeaderDelegate {
  final Widget child;
  final double extent;

  const _RoomsPinnedHeaderDelegate({
    required this.child,
    required this.extent,
  });

  @override
  double get minExtent => extent;

  @override
  double get maxExtent => extent;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => child;

  @override
  bool shouldRebuild(covariant _RoomsPinnedHeaderDelegate oldDelegate) =>
      oldDelegate.extent != extent || oldDelegate.child != child;
}

// ============================================================
// CREATE ROOM FLOATING BUTTON
// ============================================================

class RoomsScreenWithButton
    extends StatelessWidget {
  final String token;

  const RoomsScreenWithButton({
    super.key,
    required this.token,
  });

  @override
  Widget build(
    BuildContext context,
  ) {
    return RoomsScreen(
      token: token,
    );
  }
}

// ============================================================
// FRIENDS
// ============================================================

class FriendsScreen
    extends StatelessWidget {
  const FriendsScreen({
    super.key,
  });

  @override
  Widget build(
    BuildContext context,
  ) {
    return ListView(
      padding:
          const EdgeInsets.all(16),
      children: [
        Card(
          child: ListTile(
            leading:
                const CircleAvatar(
              child:
                  Icon(Icons.person),
            ),
            title:
                const Text('Friends'),
            subtitle:
                const Text(
              'Friends system will be connected here.',
            ),
            trailing:
                IconButton(
              onPressed: () {},
              icon: const Icon(
                Icons.search,
              ),
            ),
          ),
        ),
        const SizedBox(
          height: 15,
        ),
        const Center(
          child: Text(
            'No friends yet',
            style: TextStyle(
              color: Colors.grey,
              fontSize: 16,
            ),
          ),
        ),
      ],
    );
  }
}


// ============================================================
// MINDO WALLET — balance, recharge packages, history shortcuts
// ============================================================
class MindoWalletScreen extends StatefulWidget {
  final String token;
  const MindoWalletScreen({super.key, required this.token});

  @override
  State<MindoWalletScreen> createState() => _MindoWalletScreenState();
}

class _MindoWalletScreenState extends State<MindoWalletScreen> {
  static const gold = Color(0xFFFFD66B);
  static const dark = Color(0xFF080A18);
  bool loading = true;
  String? error;
  String balance = '—';
  int selectedPackage = 0;

  // Visual sample values only. Real prices/coin amounts must come from the
  // backend/Admin Dashboard before secure recharge can be enabled.
  static const List<Map<String, String>> _samplePackages = [
    {'name': 'Package 1', 'coins': '500 M Coins', 'bonus': '+ 50 Bonus Coins', 'price': '\$0.99'},
    {'name': 'Package 2', 'coins': '1,200 M Coins', 'bonus': '+ 120 Bonus Coins', 'price': '\$1.99'},
    {'name': 'Package 3', 'coins': '2,500 M Coins', 'bonus': '+ 300 Bonus Coins', 'price': '\$3.99'},
    {'name': 'Package 4', 'coins': '5,000 M Coins', 'bonus': '+ 700 Bonus Coins', 'price': '\$7.99'},
    {'name': 'Package 5', 'coins': '10,000 M Coins', 'bonus': '+ 1,500 Bonus Coins', 'price': '\$14.99'},
  ];

  @override
  void initState() {
    super.initState();
    refreshBalance();
  }

  Future<void> refreshBalance() async {
    setState(() { loading = true; error = null; });
    try {
      final response = await api.me(widget.token);
      final user = response['user'];
      if (user is! Map) throw Exception('Wallet account data missing');
      if (!mounted) return;
      setState(() { balance = user['coins']?.toString() ?? '0'; });
    } catch (e) {
      if (!mounted) return;
      setState(() { error = e.toString().replaceFirst('Exception: ', ''); });
    } finally {
      if (mounted) setState(() { loading = false; });
    }
  }

  void _notReady(String feature) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('$feature will be enabled after secure backend/payment setup.'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: dark,
      appBar: AppBar(
        backgroundColor: const Color(0xFF101329),
        foregroundColor: gold,
        title: const Text('MINDO Wallet', style: TextStyle(fontWeight: FontWeight.w900, color: gold, fontSize: 23)),
        centerTitle: true,
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/Futuristic Gold Carbon Fiber Frame.png',
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => const ColoredBox(color: dark),
          ),
          Container(color: const Color(0xE6080A18)),
          RefreshIndicator(
            color: gold,
            backgroundColor: const Color(0xFF151027),
            onRefresh: refreshBalance,
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 28),
              children: [
                Container(
                  padding: const EdgeInsets.fromLTRB(18, 18, 18, 14),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
                      colors: [Color(0xE9161027), Color(0xE6080A18), Color(0xE9221035)]),
                    borderRadius: BorderRadius.circular(26),
                    border: Border.all(color: gold, width: 1.6),
                    boxShadow: const [BoxShadow(color: Color(0x66FFB52E), blurRadius: 18, spreadRadius: 1)],
                  ),
                  child: Column(children: [
                    _mCoinLogo(size: 116),
                    const SizedBox(height: 10),
                    const Text('My Coin Balance', style: TextStyle(color: Color(0xFFFFE7A0), fontSize: 19, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    if (loading)
                      const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(color: gold))
                    else
                      Text(balance, style: const TextStyle(color: gold, fontSize: 38, fontWeight: FontWeight.w900, letterSpacing: 1)),
                    if (error != null)
                      Padding(padding: const EdgeInsets.only(top: 5), child: Text(error!, textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.orangeAccent, fontSize: 12))),
                    const SizedBox(height: 5),
                    OutlinedButton.icon(
                      onPressed: refreshBalance,
                      icon: const Icon(Icons.refresh_rounded, size: 19),
                      label: const Text('Refresh Balance'),
                      style: OutlinedButton.styleFrom(foregroundColor: gold, side: const BorderSide(color: gold),
                        shape: const StadiumBorder(), padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10)),
                    ),
                  ]),
                ),
                const SizedBox(height: 16),
                Row(children: [
                  Expanded(child: _walletAction(Icons.history_rounded, 'Coin History', () => _openWalletInfo('Coin History'))),
                  const SizedBox(width: 12),
                  Expanded(child: _walletAction(Icons.diamond_rounded, 'Diamonds', () => Navigator.push(context, MaterialPageRoute(builder: (_) => DiamondWalletScreen(token: widget.token))))),
                ]),
                const SizedBox(height: 23),
                const Text('Recharge Coins', style: TextStyle(color: gold, fontSize: 25, fontWeight: FontWeight.w900)),
                const SizedBox(height: 13),
                for (var i = 0; i < _samplePackages.length; i++)
                  _packageCard(i),
                const SizedBox(height: 12),
                ElevatedButton.icon(
                  onPressed: () => _notReady('Secure recharge/payment'),
                  icon: const Icon(Icons.arrow_forward_rounded),
                  label: const Text('RECHARGE NOW', style: TextStyle(fontWeight: FontWeight.w900, fontSize: 18, letterSpacing: .5)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: gold, foregroundColor: const Color(0xFF211328),
                    padding: const EdgeInsets.symmetric(vertical: 17),
                    elevation: 8, shadowColor: const Color(0x99FFB52E),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: Colors.white70, width: 1)),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }


Widget _mCoinLogo({required double size}) {
  return Image.asset(
    'assets/mindo_coin.png',
    width: size,
    height: size,
    fit: BoxFit.contain,
  );
}
    

  Widget _packageCard(int index) {
    final p = _samplePackages[index];
    final selected = selectedPackage == index;
    return GestureDetector(
      onTap: () => setState(() => selectedPackage = index),
      child: Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xF51B112B), Color(0xF5101020), Color(0xF52A123B)]),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: selected ? gold : const Color(0xFF8D6A32), width: selected ? 2 : 1),
          boxShadow: selected ? const [BoxShadow(color: Color(0x55FFB52E), blurRadius: 12)] : null,
        ),
        child: Row(children: [
          _mCoinLogo(size: 48),
          const SizedBox(width: 10),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(p['name']!, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14)),
            const SizedBox(height: 2),
            Text(p['coins']!, style: const TextStyle(color: gold, fontWeight: FontWeight.w900, fontSize: 16)),
            Text(p['bonus']!, style: const TextStyle(color: Color(0xFFBD80FF), fontWeight: FontWeight.w600, fontSize: 12)),
          ])),
          const SizedBox(width: 6),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(p['price']!, style: const TextStyle(color: gold, fontSize: 17, fontWeight: FontWeight.w900)),
            const SizedBox(height: 7),
            SizedBox(height: 34, child: ElevatedButton(
              onPressed: () { setState(() => selectedPackage = index); _notReady('Payment for ${p['name']}'); },
              style: ElevatedButton.styleFrom(backgroundColor: gold, foregroundColor: const Color(0xFF211328), padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
              child: const Text('Recharge', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w900)),
            )),
          ]),
        ]),
      ),
    );
  }

  Widget _walletAction(IconData icon, String title, VoidCallback onTap) {
    return OutlinedButton.icon(
      onPressed: onTap,
      icon: Icon(icon, color: gold),
      label: Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      style: OutlinedButton.styleFrom(
        backgroundColor: const Color(0xCC100B20),
        padding: const EdgeInsets.symmetric(vertical: 15, horizontal: 6),
        side: const BorderSide(color: gold, width: 1.3),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      ),
    );
  }

  void _openWalletInfo(String title) {
    if (title == 'Diamond Wallet') {
      Navigator.push(context, MaterialPageRoute(builder: (_) => DiamondWalletScreen(token: widget.token)));
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => CoinHistoryScreen(token: widget.token)),
    );
  }
}

class CoinHistoryScreen extends StatefulWidget {
  final String token;
  const CoinHistoryScreen({super.key, required this.token});

  @override
  State<CoinHistoryScreen> createState() => _CoinHistoryScreenState();
}

class _CoinHistoryScreenState extends State<CoinHistoryScreen> {
  static const gold = Color(0xFFFFD66B);
  static const dark = Color(0xFF080A18);
  List<dynamic> transactions = [];
  bool loading = true;
  String? error;

  @override
  void initState() { super.initState(); load(); }

  Future<void> load() async {
    setState(() { loading = true; error = null; });
    try {
      final data = await api.getCoinHistory(widget.token);
      if (!mounted) return;
      setState(() { transactions = data['transactions'] as List? ?? data['history'] as List? ?? []; });
    } catch (e) {
      if (!mounted) return;
      setState(() { error = e.toString().replaceFirst('Exception: ', ''); });
    } finally {
      if (mounted) setState(() { loading = false; });
    }
  }

  String _date(dynamic raw) {
    final parsed = DateTime.tryParse('$raw')?.toLocal();
    if (parsed == null) return raw == null ? 'Date unavailable' : '$raw';
    String two(int n) => n.toString().padLeft(2, '0');
    return '${parsed.year}-${two(parsed.month)}-${two(parsed.day)}  ${two(parsed.hour)}:${two(parsed.minute)}:${two(parsed.second)}';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: dark,
      appBar: AppBar(
        title: const Text('Coin History'),
        backgroundColor: const Color(0xFF101329),
        foregroundColor: gold,
        actions: [IconButton(onPressed: load, icon: const Icon(Icons.refresh_rounded))],
      ),
      body: loading
          ? const Center(child: CircularProgressIndicator(color: gold))
          : error != null
              ? Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.redAccent))))
              : transactions.isEmpty
                  ? const Center(child: Text('No coin transactions yet', style: TextStyle(color: Colors.white70)))
                  : RefreshIndicator(
                      color: gold,
                      onRefresh: load,
                      child: ListView.separated(
                        padding: const EdgeInsets.all(14),
                        itemCount: transactions.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (context, index) {
                          final t = Map<String, dynamic>.from(transactions[index] as Map);
                          final delta = int.tryParse('${t['coins_delta'] ?? t['amount'] ?? t['coins'] ?? 0}') ?? 0;
                          final type = '${t['type'] ?? t['transaction_type'] ?? t['description'] ?? 'Coin transaction'}';
                          final status = '${t['status'] ?? 'success'}';
                          final time = t['created_at'] ?? t['timestamp'] ?? t['createdAt'];
                          return Container(
                            padding: const EdgeInsets.all(15),
                            decoration: BoxDecoration(color: const Color(0xFF171225), borderRadius: BorderRadius.circular(16), border: Border.all(color: const Color(0xFF8D6A32))),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Row(children: [
                                Image.asset('assets/mindo_coin.png', width: 28, height: 28, fit: BoxFit.contain),
                                const SizedBox(width: 9),
                                Expanded(child: Text(type, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15))),
                                Text(delta >= 0 ? '+$delta' : '$delta', style: TextStyle(color: delta >= 0 ? Colors.greenAccent : Colors.redAccent, fontWeight: FontWeight.w900)),
                              ]),
                              const SizedBox(height: 8),
                              Text(_date(time), style: const TextStyle(color: Colors.white60, fontSize: 12)),
                              const SizedBox(height: 5),
                              Text('Status: ${status.toUpperCase()}', style: TextStyle(color: status.toLowerCase() == 'success' ? Colors.greenAccent : Colors.orangeAccent, fontSize: 11, fontWeight: FontWeight.bold)),
                              if (t['id'] != null) Text('Transaction ID: ${t['id']}', style: const TextStyle(color: Colors.white38, fontSize: 10)),
                              if (t['balance_after'] != null || t['coins_balance_after'] != null)
                                Text('Balance after: ${t['balance_after'] ?? t['coins_balance_after']} M Coins', style: const TextStyle(color: Colors.white54, fontSize: 11)),
                            ]),
                          );
                        },
                      ),
                    ),
    );
  }
}


class DiamondWalletScreen extends StatefulWidget {
  final String token;
  const DiamondWalletScreen({super.key, required this.token});
  @override
  State<DiamondWalletScreen> createState() => _DiamondWalletScreenState();
}

class _DiamondWalletScreenState extends State<DiamondWalletScreen> {
  static const gold = Color(0xFFFFD66B);
  static const dark = Color(0xFF080A18);
  final controller = TextEditingController(text: '1000');
  Map<String, dynamic> config = {};
  int diamonds = 0;
  int coins = 0;
  bool loading = true;
  bool exchanging = false;
  String? error;
  int get amount => int.tryParse(controller.text.trim()) ?? 0;
  int get estimatedCoins {
    if (config['enabled'] != true) return 0;
    final perD = int.tryParse('${config['diamonds_per_exchange'] ?? 0}') ?? 0;
    final perC = int.tryParse('${config['coins_per_exchange'] ?? 0}') ?? 0;
    return perD > 0 && perC > 0 && amount > 0 && amount % perD == 0
        ? (amount ~/ perD) * perC
        : 0;
  }

  @override void initState() { super.initState(); load(); }
  @override void dispose() { controller.dispose(); super.dispose(); }

  Future<void> load() async {
    setState(() { loading = true; error = null; });
    try {
      final data = await api.getDiamondExchange(widget.token);
      // Server contract: {diamonds, coins, exchange:{...}}.
      // Keep compatibility with the earlier nested balance/config response too.
      final b = data['balance'] is Map ? data['balance'] as Map : data;
      final rawConfig = data['exchange'] is Map
          ? data['exchange'] as Map
          : (data['config'] is Map ? data['config'] as Map : <String, dynamic>{});
      if (!mounted) return;
      setState(() {
        config = Map<String, dynamic>.from(rawConfig);
        diamonds = int.tryParse('${b['diamonds'] ?? 0}') ?? 0;
        coins = int.tryParse('${b['coins'] ?? 0}') ?? 0;
      });
    } catch (e) { if (mounted) setState(() { error = e.toString().replaceFirst('Exception: ', ''); }); }
    finally { if (mounted) setState(() { loading = false; }); }
  }

  Future<void> exchange() async {
    if (config['enabled'] != true) { setState(() { error = 'Diamond exchange is not enabled by the admin yet.'; }); return; }
    if (amount <= 0 || estimatedCoins <= 0) { setState(() { error = 'Enter a valid amount in the configured exchange multiple.'; }); return; }
    final min = int.tryParse('${config['min_diamonds'] ?? 1}') ?? 1;
    final max = int.tryParse('${config['max_diamonds'] ?? 100000}') ?? 100000;
    if (amount < min || amount > max) { setState(() { error = 'Amount must be between $min and $max diamonds.'; }); return; }
    final confirm = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(backgroundColor: const Color(0xFF171225), title: const Text('Confirm Exchange', style: TextStyle(color: gold)), content: Text('Exchange $amount diamonds for $estimatedCoins M Coins?', style: const TextStyle(color: Colors.white70)), actions: [TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')), ElevatedButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Exchange'))]));
    if (confirm != true) return;
    setState(() { exchanging = true; error = null; });
    try {
      final result = await api.exchangeDiamonds(widget.token, amount);
      await load();
      if (!mounted) return;
      final exchanged = result['diamondsExchanged'] ?? result['diamonds_exchanged'] ?? amount;
      final received = result['coinsReceived'] ?? result['coins_received'] ?? estimatedCoins;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Success! $exchanged diamonds exchanged for $received M Coins.')));
    } catch (e) { if (mounted) setState(() { error = e.toString().replaceFirst('Exception: ', ''); }); }
    finally { if (mounted) setState(() { exchanging = false; }); }
  }

  @override Widget build(BuildContext context) {
    final enabled = config['enabled'] == true;
    return Scaffold(backgroundColor: dark, appBar: AppBar(title: const Text('Diamond Exchange', style: TextStyle(fontWeight: FontWeight.w900)), backgroundColor: const Color(0xFF101329), foregroundColor: gold, actions: [IconButton(tooltip: 'Diamond History', onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => DiamondHistoryScreen(token: widget.token))), icon: const Icon(Icons.history_rounded))]),
      body: Stack(fit: StackFit.expand, children: [Image.asset('assets/Futuristic Gold Carbon Fiber Frame.png', fit: BoxFit.cover, errorBuilder: (_, __, ___) => const ColoredBox(color: dark)), Container(color: const Color(0xE6080A18)), RefreshIndicator(color: gold, onRefresh: load, child: ListView(padding: const EdgeInsets.all(18), children: [
        Container(padding: const EdgeInsets.all(20), decoration: BoxDecoration(gradient: const LinearGradient(colors: [Color(0xE9221035), Color(0xE6080A18)]), borderRadius: BorderRadius.circular(24), border: Border.all(color: gold)), child: Column(children: [const Icon(Icons.diamond_rounded, size: 76, color: Color(0xFFB58CFF), shadows: [Shadow(color: Color(0xFF8A2BE2), blurRadius: 22)]), const SizedBox(height: 8), const Text('MY DIAMONDS', style: TextStyle(color: Colors.white70, fontWeight: FontWeight.bold)), Text(loading ? '...' : '$diamonds', style: const TextStyle(color: Color(0xFFD9B7FF), fontSize: 34, fontWeight: FontWeight.w900)), const SizedBox(height: 12), const Divider(color: Colors.white24), Row(mainAxisAlignment: MainAxisAlignment.center, children: [Image.asset('assets/mindo_coin.png', width: 34, height: 34, fit: BoxFit.contain), const SizedBox(width: 9), Column(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('MY M COINS', style: TextStyle(color: Colors.white70, fontWeight: FontWeight.bold)), Text('$coins', style: const TextStyle(color: gold, fontSize: 24, fontWeight: FontWeight.w900))])])])),
        const SizedBox(height: 20), const Text('EXCHANGE DIAMONDS', style: TextStyle(color: gold, fontSize: 22, fontWeight: FontWeight.w900)), const SizedBox(height: 12),
        Container(padding: const EdgeInsets.all(16), decoration: BoxDecoration(color: const Color(0xE9151027), borderRadius: BorderRadius.circular(18), border: Border.all(color: const Color(0xFF8D6A32))), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('Diamonds to exchange', style: TextStyle(color: Colors.white70)), const SizedBox(height: 8), TextField(controller: controller, keyboardType: TextInputType.number, inputFormatters: [FilteringTextInputFormatter.digitsOnly], onChanged: (_) => setState(() {}), style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.bold), decoration: InputDecoration(prefixIcon: const Icon(Icons.diamond_rounded, color: Color(0xFFD9B7FF)), filled: true, fillColor: const Color(0xFF080A18), border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)), hintText: 'Enter diamonds', hintStyle: const TextStyle(color: Colors.white38))), const SizedBox(height: 12), Text(config['enabled'] == true ? 'Rate: ${config['diamonds_per_exchange']} Diamonds = ${config['coins_per_exchange']} M Coins' : 'Diamond exchange is currently disabled by admin', style: const TextStyle(color: gold, fontWeight: FontWeight.bold)), const SizedBox(height: 12), Row(children: [const Expanded(child: Text('You will receive', style: TextStyle(color: Colors.white70))), const Icon(Icons.arrow_forward_rounded, color: gold), const SizedBox(width: 8), Image.asset('assets/mindo_coin.png', width: 28, height: 28, fit: BoxFit.contain), const SizedBox(width: 6), Text('$estimatedCoins', style: const TextStyle(color: gold, fontSize: 24, fontWeight: FontWeight.w900))]), if (error != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(error!, style: const TextStyle(color: Colors.redAccent))), ])),
        const SizedBox(height: 14),
        SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: loading || exchanging || !enabled ? null : exchange,
            icon: exchanging
                ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.check_circle_outline_rounded),
            label: Text(!enabled ? 'EXCHANGE DISABLED' : exchanging ? 'PROCESSING...' : 'CONFIRM EXCHANGE'),
            style: ElevatedButton.styleFrom(
              backgroundColor: gold,
              foregroundColor: const Color(0xFF211328),
              padding: const EdgeInsets.symmetric(vertical: 16),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
          ),
        ),
      ]))]));
  }
}


class DiamondHistoryScreen extends StatefulWidget {
  final String token;

  const DiamondHistoryScreen({
    super.key,
    required this.token,
  });

  @override
  State<DiamondHistoryScreen> createState() =>
      _DiamondHistoryScreenState();
}

class _DiamondHistoryScreenState
    extends State<DiamondHistoryScreen> {
  static const gold = Color(0xFFFFD66B);

  List<dynamic> transactions = [];
  bool loading = true;
  String? error;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    setState(() {
      loading = true;
      error = null;
    });

    try {
      final data = await api.getDiamondHistory(widget.token);

      if (!mounted) return;

      setState(() {
        transactions = data['transactions'] as List? ?? [];
      });
    } catch (e) {
      if (!mounted) return;

      setState(() {
        error = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) {
        setState(() {
          loading = false;
        });
      }
    }
  }

  String fmt(dynamic raw) {
    final d = DateTime.tryParse('$raw')?.toLocal();
    if (d == null) return '$raw';

    final mm = d.month.toString().padLeft(2, '0');
    final dd = d.day.toString().padLeft(2, '0');
    final hh = d.hour.toString().padLeft(2, '0');
    final min = d.minute.toString().padLeft(2, '0');
    final ss = d.second.toString().padLeft(2, '0');

    return '${d.year}-$mm-$dd  $hh:$min:$ss';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF080A18),
      appBar: AppBar(
        title: const Text('Diamond History'),
        backgroundColor: const Color(0xFF101329),
        foregroundColor: gold,
        actions: [
          IconButton(
            onPressed: load,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: loading
          ? const Center(
              child: CircularProgressIndicator(color: gold),
            )
          : error != null
              ? Center(
                  child: Text(
                    error!,
                    style: const TextStyle(color: Colors.redAccent),
                  ),
                )
              : transactions.isEmpty
                  ? const Center(
                      child: Text(
                        'No diamond transactions yet',
                        style: TextStyle(color: Colors.white70),
                      ),
                    )
                  : RefreshIndicator(
                      color: gold,
                      onRefresh: load,
                      child: ListView.separated(
                        padding: const EdgeInsets.all(14),
                        itemCount: transactions.length,
                        separatorBuilder: (_, __) =>
                            const SizedBox(height: 10),
                        itemBuilder: (context, i) {
                          final t = Map<String, dynamic>.from(
                            transactions[i] as Map,
                          );

                          final currency = '${t['currency'] ?? 'diamonds'}';
                          final amount = int.tryParse('${t['amount'] ?? 0}') ?? 0;
                          final details = t['details'] is Map
                              ? Map<String, dynamic>.from(t['details'] as Map)
                              : <String, dynamic>{};
                          final isGiftIncome = '${t['kind'] ?? ''}' == 'gift_income';
                          final isExchangeOut = '${t['kind'] ?? ''}' == 'diamond_exchange_out';
                          final deltaD = currency == 'diamonds' ? amount : 0;
                          final deltaC = currency == 'coins' ? amount : 0;
                          final coinsReceived = int.tryParse('${details['coins_received'] ?? details['coinsReceived'] ?? 0}') ?? 0;
                          final giftCoinValue = int.tryParse('${details['coin_amount'] ?? 0}') ?? 0;
                          final status = '${t['status'] ?? 'success'}';
                          final title = isGiftIncome ? 'Gift Income' : (isExchangeOut ? 'Diamond Exchange' : 'Diamond Transaction');

                          return Container(
                            padding: const EdgeInsets.all(15),
                            decoration: BoxDecoration(
                              color: const Color(0xFF171225),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                color: const Color(0xFF8D6A32),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Icon(
                                      Icons.diamond_rounded,
                                      color: Color(0xFFD9B7FF),
                                      size: 28,
                                    ),
                                    const SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        title,
                                        style: TextStyle(
                                          color: Colors.white,
                                          fontWeight: FontWeight.bold,
                                          fontSize: 16,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      status.toUpperCase(),
                                      style: TextStyle(
                                        color: status.toLowerCase() == 'success'
                                            ? Colors.greenAccent
                                            : Colors.orangeAccent,
                                        fontWeight: FontWeight.bold,
                                        fontSize: 11,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Text(
                                  fmt(t['created_at']),
                                  style: const TextStyle(
                                    color: Colors.white60,
                                    fontSize: 12,
                                  ),
                                ),
                                const SizedBox(height: 8),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        isGiftIncome ? 'Diamonds received' : 'Diamonds exchanged',
                                        style: TextStyle(
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      deltaD < 0 ? '${-deltaD}' : '+$deltaD',
                                      style: const TextStyle(
                                        color: Color(0xFFD9B7FF),
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        isGiftIncome ? 'Gift value (Coins)' : 'M Coins received',
                                        style: TextStyle(
                                          color: Colors.white70,
                                        ),
                                      ),
                                    ),
                                    Text(
                                      isGiftIncome ? '$giftCoinValue' : (coinsReceived > 0 ? '+$coinsReceived' : (deltaC > 0 ? '+$deltaC' : '$deltaC')),
                                      style: const TextStyle(
                                        color: gold,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 5),
                                Text(
                                  'Transaction ID: ${t['id']}',
                                  style: const TextStyle(
                                    color: Colors.white38,
                                    fontSize: 10,
                                  ),
                                ),
                                Text(
                                  'Balances after: '
                                  'Balance after: ${t['balance_after']} $currency',
                                  style: const TextStyle(
                                    color: Colors.white54,
                                    fontSize: 11,
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    ),
    );
  }
}



// ============================================================
// MINDO SETTINGS + FEEDBACK
// UI is ready locally; server persistence/reply APIs are connected
// in the backend integration phase.
// ============================================================

const Color _mindoSettingsBg = Color(0xFFF7F5FA);
const Color _mindoPink = Color(0xFFE85D9E);
const Color _mindoPurple = Color(0xFF7040B8);

class MindoSettingsScreen extends StatelessWidget {
  final String token;
  final Map<String, dynamic> user;
  const MindoSettingsScreen({super.key, required this.token, required this.user});

  void _open(BuildContext context, Widget page) => Navigator.push(
    context, MaterialPageRoute(builder: (_) => page));

  @override
  Widget build(BuildContext context) {
    final rows = <(IconData, String, Widget)>[
      (Icons.phone_android_rounded, 'Account', MindoAccountSettingsScreen(token: token, user: user)),
      (Icons.cleaning_services_rounded, 'Clear Cache', const MindoClearCacheScreen()),
      (Icons.block_rounded, 'Black List', MindoBlacklistScreen(token: token)),
      (Icons.info_outline_rounded, 'About Us', const MindoAboutScreen()),
      (Icons.description_outlined, 'User Agreement', const MindoLegalScreen(title: 'User Agreement', isPrivacy: false)),
      (Icons.privacy_tip_outlined, 'Privacy Policy', const MindoLegalScreen(title: 'Privacy Policy', isPrivacy: true)),
    ];
    return Scaffold(
      backgroundColor: _mindoSettingsBg,
      appBar: AppBar(title: const Text('Settings', style: TextStyle(fontWeight: FontWeight.w700)), centerTitle: true,
        backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0,
        leading: IconButton(icon: const Icon(Icons.arrow_back, color: _mindoPink), onPressed: () => Navigator.pop(context))),
      body: ListView(padding: const EdgeInsets.fromLTRB(16, 12, 16, 28), children: [
        Container(padding: const EdgeInsets.all(18), decoration: BoxDecoration(
          gradient: const LinearGradient(colors: [Color(0xFFFFE7F1), Color(0xFFEDE5FF)]),
          borderRadius: BorderRadius.circular(20)), child: const Row(children: [
            Icon(Icons.settings_suggest_rounded, size: 38, color: _mindoPurple), SizedBox(width: 12),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('MINDO VOICE CHAT', style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold, color: Color(0xFF34264F))),
              SizedBox(height: 3), Text('Manage your account and preferences', style: TextStyle(color: Color(0xFF746A83), fontSize: 12)),
            ]))
          ])),
        const SizedBox(height: 18),
        ...rows.map((r) => Container(margin: const EdgeInsets.only(bottom: 10), decoration: BoxDecoration(
          color: Colors.white, borderRadius: BorderRadius.circular(15), boxShadow: const [BoxShadow(color: Color(0x0D3D245F), blurRadius: 10, offset: Offset(0, 3))]),
          child: ListTile(contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 5),
            leading: CircleAvatar(backgroundColor: const Color(0xFFFCEAF2), child: Icon(r.$1, color: _mindoPink)),
            title: Text(r.$2, style: const TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF332B40))),
            trailing: const Icon(Icons.chevron_right_rounded, color: Color(0xFF9B91A7)),
            onTap: () => _open(context, r.$3)))),
      ]),
    );
  }
}

class MindoAccountSettingsScreen extends StatefulWidget {
  final String token; final Map<String, dynamic> user;
  const MindoAccountSettingsScreen({super.key, required this.token, required this.user});
  @override State<MindoAccountSettingsScreen> createState() => _MindoAccountSettingsScreenState();
}
class _MindoAccountSettingsScreenState extends State<MindoAccountSettingsScreen> {
  final phone = TextEditingController(); final password = TextEditingController();
  final confirm = TextEditingController(); final oldPassword = TextEditingController();
  final newPassword = TextEditingController(); final confirmNew = TextEditingController();
  String countryCode = '+971'; String countryFlag = '🇦🇪';
  bool googleBound = false, facebookBound = false;
  @override void dispose() { phone.dispose(); password.dispose(); confirm.dispose(); oldPassword.dispose(); newPassword.dispose(); confirmNew.dispose(); super.dispose(); }
  void notice(String text) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  Widget field(TextEditingController c, String hint, {bool obscure = false, TextInputType? type}) => Padding(padding: const EdgeInsets.only(bottom: 12), child: TextField(controller: c, obscureText: obscure, keyboardType: type, decoration: InputDecoration(hintText: hint, filled: true, fillColor: Colors.white, border: OutlineInputBorder(borderRadius: BorderRadius.circular(13), borderSide: BorderSide.none), contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 15))));
  Widget section(String title, List<Widget> children) => Container(margin: const EdgeInsets.only(bottom: 14), padding: const EdgeInsets.all(16), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(17)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: _mindoPurple)), const SizedBox(height: 14), ...children]));
  @override Widget build(BuildContext context) => Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: const Text('Account'), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0), body: ListView(padding: const EdgeInsets.all(16), children: [
    section('Change Account Number', [Row(children: [DropdownButton<String>(value: countryCode, items: const [DropdownMenuItem(value: '+971', child: Text('🇦🇪 +971')), DropdownMenuItem(value: '+92', child: Text('🇵🇰 +92')), DropdownMenuItem(value: '+91', child: Text('🇮🇳 +91')), DropdownMenuItem(value: '+1', child: Text('🇺🇸 +1')), DropdownMenuItem(value: '+44', child: Text('🇬🇧 +44'))], onChanged: (v) => setState(() => countryCode = v ?? '+971')), const SizedBox(width: 8), Expanded(child: field(phone, 'New phone number', type: TextInputType.phone))]), field(password, 'Current password', obscure: true), field(confirm, 'Confirm password', obscure: true), _mindoAction('Save Number', () => notice('Phone change request is ready. OTP is temporarily disabled; server verification will be connected later.'))]),
    section('Change Password', [Row(children: [DropdownButton<String>(value: countryCode, items: const [DropdownMenuItem(value: '+971', child: Text('🇦🇪 +971')), DropdownMenuItem(value: '+92', child: Text('🇵🇰 +92')), DropdownMenuItem(value: '+91', child: Text('🇮🇳 +91')), DropdownMenuItem(value: '+1', child: Text('🇺🇸 +1')), DropdownMenuItem(value: '+44', child: Text('🇬🇧 +44'))], onChanged: (v) => setState(() => countryCode = v ?? '+971')), const SizedBox(width: 8), Expanded(child: field(phone, 'Registered phone number', type: TextInputType.phone))]), field(oldPassword, 'Old password', obscure: true), field(newPassword, 'New password', obscure: true), field(confirmNew, 'Confirm new password', obscure: true), _mindoAction('Update Password', () => notice('Password update form ready; secure backend verification will be connected later.'))]),
    section('Linked Accounts', [ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.g_mobiledata, size: 32), title: const Text('Google'), subtitle: Text(googleBound ? 'Bound' : 'Not connected'), trailing: TextButton(onPressed: () => setState(() => googleBound = !googleBound), child: Text(googleBound ? 'Unlink' : 'Bind'))), const Divider(height: 1), ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.facebook, color: Colors.blue, size: 28), title: const Text('Facebook'), subtitle: Text(facebookBound ? 'Bound' : 'Not connected'), trailing: TextButton(onPressed: () => setState(() => facebookBound = !facebookBound), child: Text(facebookBound ? 'Unlink' : 'Bind')))]),
    const Text('Phone OTP is temporarily disabled. Account changes must be verified securely by the server.', style: TextStyle(color: Colors.black54, fontSize: 12)),
  ]));
}

Widget _mindoAction(String label, VoidCallback onTap) => SizedBox(width: double.infinity, child: ElevatedButton(onPressed: onTap, style: ElevatedButton.styleFrom(backgroundColor: _mindoPurple, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 14), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(13))), child: Text(label, style: const TextStyle(fontWeight: FontWeight.bold))));

class MindoClearCacheScreen extends StatelessWidget {
  const MindoClearCacheScreen({super.key});
  @override Widget build(BuildContext context) => Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: const Text('Clear Cache'), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0), body: Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [const Icon(Icons.cleaning_services_rounded, size: 70, color: _mindoPurple), const SizedBox(height: 14), const Text('Clear temporary cache files', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)), const SizedBox(height: 8), const Text('Your login, wallet, coins, diamonds, gifts and messages will remain safe.', textAlign: TextAlign.center, style: TextStyle(color: Colors.black54)), const SizedBox(height: 22), _mindoAction('Clear Cache', () async { final yes = await showDialog<bool>(context: context, builder: (d) => AlertDialog(title: const Text('Clear Cache'), content: const Text('Are you sure to clear the cache?'), actions: [TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')), ElevatedButton(onPressed: () => Navigator.pop(d, true), child: const Text('Confirm'))])); if (yes == true && context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cache Cleared Successfully'))); })]))));
}

class MindoBlacklistScreen extends StatelessWidget {
  final String token; const MindoBlacklistScreen({super.key, required this.token});
  @override Widget build(BuildContext context) => Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: const Text('Black List'), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0), body: ListView(padding: const EdgeInsets.all(16), children: [Container(padding: const EdgeInsets.all(14), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(15)), child: const Text('Blocked users cannot visit your profile or send you private messages. Existing chat history is not deleted.')), const SizedBox(height: 12), ...List.generate(3, (i) => Card(color: Colors.white, child: ListTile(leading: const CircleAvatar(child: Icon(Icons.person)), title: Text(['Blocked User ${i+1}', 'Mindo Member ${i+2}', 'Voice User ${i+3}'][i]), subtitle: Text('User ID: ${179121+i}'), trailing: TextButton(onPressed: () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Unblock action will sync with the server.'))), child: const Text('Unblock')))))]));
}

class MindoAboutScreen extends StatelessWidget {
  const MindoAboutScreen({super.key});
  @override Widget build(BuildContext context) => Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: const Text('About Us'), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0), body: ListView(padding: const EdgeInsets.all(24), children: [const SizedBox(height: 20), Center(child: Container(width: 112, height: 112, decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFFEDE5FF)), child: const Icon(Icons.graphic_eq_rounded, size: 65, color: _mindoPurple))), const SizedBox(height: 18), const Center(child: Text('MINDO VOICE CHAT', style: TextStyle(fontSize: 23, fontWeight: FontWeight.bold, color: Color(0xFF34264F)))), const SizedBox(height: 5), const Center(child: Text('Version 1.0.0', style: TextStyle(color: Colors.black54))), const SizedBox(height: 28), const Text('Meet the MINDO VOICE CHAT Family', textAlign: TextAlign.center, style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold, color: _mindoPurple)), const SizedBox(height: 12), const Text('MINDO VOICE CHAT brings people together through live group voice rooms. Discover communities, meet new friends, share conversations and enjoy a welcoming social experience.', textAlign: TextAlign.center, style: TextStyle(height: 1.6, color: Color(0xFF655D70))), const SizedBox(height: 18), const Text('Connect globally. Share moments. Make new friends.', textAlign: TextAlign.center, style: TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF8B5BB5)))]));
}

class MindoLegalScreen extends StatelessWidget {
  final String title; final bool isPrivacy;
  const MindoLegalScreen({super.key, required this.title, required this.isPrivacy});
  @override Widget build(BuildContext context) {
    final sections = isPrivacy ? <String, String>{
      'Information We Collect': 'We may process account details, profile information, user-submitted content, wallet and transaction records, and technical data needed to operate and secure the service.',
      'How We Use Information': 'Information is used to provide accounts, voice rooms, chat, gifts, wallet services, support, safety, fraud prevention and service improvements.',
      'Voice Rooms and Messages': 'Live audio is processed to deliver real-time communication. MINDO does not record or store voice-room audio in its database. Private messages are not routinely inspected; Main Admin access, when necessary, must have a stated reason and an audit record. Sub Admins have no default private-message access.',
      'Safety and Moderation': 'We may review reported content and use automated checks for prohibited content and restricted words. Voice moderation may process speech transiently; audio recordings are not retained.',
      'Sharing and Security': 'Information may be shared with essential service providers, authorized administrators when needed, or authorities where legally required. Reasonable safeguards are used, but no system can guarantee absolute security.',
      'Retention and Account Closure': 'Self-service account deletion is not available. Exceptional account-closure requests may be reviewed by Main Admin. Records may be retained where needed for security, disputes, financial records or legal obligations.',
      'Your Choices and Updates': 'You are responsible for keeping account details accurate. This policy may be updated as the app and applicable requirements change.',
    } : <String, String>{
      'Acceptance': 'By creating an account or using MINDO VOICE CHAT, you agree to these terms. If you do not agree, do not use the service.',
      'Accounts': 'Keep your login details secure and provide accurate information. You are responsible for activity performed through your account.',
      'Community Conduct': 'Do not harass, threaten, impersonate, exploit, or abuse other users. Nude, sexually explicit, vulgar, hateful or otherwise prohibited content is not allowed in profiles, rooms, messages or uploads.',
      'Voice Rooms and Content': 'Respect room owners, moderators and other participants. Do not misuse voice, chat, profile or room features or attempt to bypass moderation.',
      'Coins, Diamonds and Gifts': 'Virtual items are governed by the package, pricing and transaction rules displayed in the app. Do not attempt unauthorized top-ups, transfers, refunds or manipulation of balances.',
      'Agencies and Hosts': 'Agency owners, hosts and agents must follow app rules and dashboard-configured targets, commissions and operational requirements.',
      'Enforcement': 'MINDO may warn, restrict, suspend or terminate access for violations, abuse, fraud, security risks or legal requirements.',
      'Changes and Availability': 'Features may change, be updated or become temporarily unavailable. Continued use after updated terms are published means you accept the revised terms.',
    };
    return Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: Text(title), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0), body: ListView(padding: const EdgeInsets.all(18), children: [Text('MINDO VOICE CHAT', style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold, color: _mindoPurple)), const SizedBox(height: 6), const Text('Please read this information carefully.', style: TextStyle(color: Colors.black54)), const SizedBox(height: 16), ...sections.entries.map((e) => Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.all(15), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(14)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(e.key, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15)), const SizedBox(height: 7), Text(e.value, style: const TextStyle(height: 1.5, color: Color(0xFF625B6B)))]))), const Text('These in-app drafts must be reviewed against the final technical implementation and applicable laws before publication.', style: TextStyle(fontSize: 11, color: Colors.black45))]));
  }
}

class MindoFeedbackScreen extends StatefulWidget {
  final String token; final Map<String, dynamic> user;
  const MindoFeedbackScreen({super.key, required this.token, required this.user});
  @override State<MindoFeedbackScreen> createState() => _MindoFeedbackScreenState();
}
class _MindoFeedbackScreenState extends State<MindoFeedbackScreen> {
  final details = TextEditingController(); final whatsapp = TextEditingController();
  String type = 'Suggestion'; String dialCode = '+971'; String flag = '🇦🇪';
  XFile? screenshot; final List<Map<String, String>> submitted = [];
  bool get canSubmit => details.text.trim().isNotEmpty;
  @override void dispose() { details.dispose(); whatsapp.dispose(); super.dispose(); }
  Future<void> chooseImage() async { try { final picker = ImagePicker(); final image = await picker.pickImage(source: ImageSource.gallery, imageQuality: 82); if (image != null) setState(() => screenshot = image); } catch (_) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Unable to select image.'))); } }
  String get userId => '${widget.user['uid'] ?? widget.user['id'] ?? 'Your User ID'}';
  void submit() { if (!canSubmit) { ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Please enter feedback details.'))); return; }
    final id = 'MFD-${DateTime.now().millisecondsSinceEpoch}';
    setState(() { submitted.insert(0, {'id': id, 'type': type, 'details': details.text.trim(), 'status': 'Pending', 'reply': 'No admin reply yet', 'whatsapp': whatsapp.text.trim().isEmpty ? 'Not provided' : '$dialCode ${whatsapp.text.trim()}', 'date': DateTime.now().toString().substring(0, 16)}); details.clear(); whatsapp.clear(); screenshot = null; });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Feedback submitted. Your MFD ID is $id')));
  }
  @override Widget build(BuildContext context) => DefaultTabController(length: 2, child: Scaffold(backgroundColor: _mindoSettingsBg, appBar: AppBar(title: const Text('Feedback'), backgroundColor: _mindoSettingsBg, foregroundColor: const Color(0xFF29233A), elevation: 0, bottom: const TabBar(labelColor: _mindoPurple, unselectedLabelColor: Colors.black54, indicatorColor: _mindoPink, tabs: [Tab(text: 'Send Feedback'), Tab(text: 'My Feedback')])), body: TabBarView(children: [ListView(padding: const EdgeInsets.all(16), children: [Container(padding: const EdgeInsets.all(16), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [const Text('Feedback Type', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 9), DropdownButtonFormField<String>(value: type, decoration: InputDecoration(filled: true, fillColor: _mindoSettingsBg, border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none)), items: const ['Suggestion', 'Bug Report', 'Complaint', 'Other'].map((v) => DropdownMenuItem(value: v, child: Text(v))).toList(), onChanged: (v) => setState(() => type = v ?? 'Suggestion')), const SizedBox(height: 15), const Text('Feedback Details', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 8), TextField(controller: details, maxLines: 6, onChanged: (_) => setState(() {}), decoration: InputDecoration(hintText: 'Describe your feedback or problem...', filled: true, fillColor: _mindoSettingsBg, border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none))), const SizedBox(height: 15), const Text('Screenshot (Optional)', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 8), OutlinedButton.icon(onPressed: chooseImage, icon: const Icon(Icons.add_photo_alternate_outlined), label: Text(screenshot == null ? 'Attach Screenshot' : 'Screenshot Selected')), if (screenshot != null) Padding(padding: const EdgeInsets.only(top: 5), child: Text(screenshot!.name, maxLines: 1, overflow: TextOverflow.ellipsis)), const SizedBox(height: 15), const Text('WhatsApp Number (Optional)', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 8), Row(children: [DropdownButton<String>(value: dialCode, items: const [DropdownMenuItem(value: '+971', child: Text('🇦🇪 +971')), DropdownMenuItem(value: '+92', child: Text('🇵🇰 +92')), DropdownMenuItem(value: '+91', child: Text('🇮🇳 +91')), DropdownMenuItem(value: '+1', child: Text('🇺🇸 +1')), DropdownMenuItem(value: '+44', child: Text('🇬🇧 +44'))], onChanged: (v) => setState(() => dialCode = v ?? '+971')), const SizedBox(width: 8), Expanded(child: TextField(controller: whatsapp, keyboardType: TextInputType.phone, decoration: InputDecoration(hintText: 'WhatsApp number', filled: true, fillColor: _mindoSettingsBg, border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none))))]), const SizedBox(height: 12), Text('User ID: $userId', style: const TextStyle(color: Colors.black54, fontSize: 12)), const SizedBox(height: 14), _mindoAction('Submit Feedback', submit)])), const Padding(padding: EdgeInsets.only(top: 10), child: Text('WhatsApp number is optional. We will use it only if you provide it for follow-up.', textAlign: TextAlign.center, style: TextStyle(fontSize: 11, color: Colors.black54)))]), submitted.isEmpty ? const Center(child: Text('No feedback submitted yet.')) : ListView.builder(padding: const EdgeInsets.all(16), itemCount: submitted.length, itemBuilder: (context, i) { final f = submitted[i]; return Container(margin: const EdgeInsets.only(bottom: 12), padding: const EdgeInsets.all(15), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(15)), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Row(children: [Expanded(child: Text(f['type']!, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16))), Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5), decoration: BoxDecoration(color: const Color(0xFFFFF0D9), borderRadius: BorderRadius.circular(20)), child: Text(f['status']!, style: const TextStyle(fontSize: 11, color: Color(0xFF9A641A))))]), const SizedBox(height: 8), SelectableText('MFD ID: ${f['id']}', style: const TextStyle(fontWeight: FontWeight.bold, color: _mindoPurple)), const SizedBox(height: 5), Text(f['details']!), const SizedBox(height: 7), Text('WhatsApp: ${f['whatsapp']}', style: const TextStyle(fontSize: 12, color: Colors.black54)), Text('Submitted: ${f['date']}', style: const TextStyle(fontSize: 11, color: Colors.black45)), const Divider(height: 20), const Text('Admin Reply', style: TextStyle(fontWeight: FontWeight.bold)), Text(f['reply']!, style: const TextStyle(color: Colors.black54))])); })])));
}

// ============================================================
// PERSONAL PROFILE
// ============================================================

class ProfileScreen extends StatefulWidget {
  final String token;

  const ProfileScreen({
    super.key,
    required this.token,
  });

  @override
  State<ProfileScreen> createState() =>
      _ProfileScreenState();
}

class _ProfileScreenState
    extends State<ProfileScreen> {
  Map<String, dynamic>? user;
  bool loading = true;
    
    double _cosWheel(double radians) => math.cos(radians);
double _sinWheel(double radians) => math.sin(radians);

  @override
  void initState() {
    super.initState();
    loadProfile();
  }

  Future<void> loadProfile() async {
    try {
      final result =
          await api.me(widget.token);

      if (!mounted) return;

      setState(() {
        user = Map<String, dynamic>.from(
          result['user'] ?? {},
        );
      });
    } catch (e) {
      if (!mounted) return;

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            e.toString().replaceFirst(
              'Exception: ',
              '',
            ),
          ),
        ),
      );
    } finally {
      if (!mounted) return;

      setState(() {
        loading = false;
      });
    }
  }

  Future<void> openEditProfile() async {
    if (user == null) return;

    final updatedUser =
        await Navigator.push<Map<String, dynamic>>(
      context,
      MaterialPageRoute(
        builder: (_) => EditProfileScreen(
          token: widget.token,
          user: user!,
        ),
      ),
    );

    if (!mounted) return;

    if (updatedUser != null) {
      setState(() {
        user = updatedUser;
      });
    } else {
      await loadProfile();
    }
  }

  Future<void> confirmLogout() async {
    final shouldLogout =
        await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        return AlertDialog(
          title: const Text(
            'Logout',
          ),
          content: const Text(
            'Are you sure you want to logout?',
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(
                  dialogContext,
                  false,
                );
              },
              child: const Text(
                'Cancel',
              ),
            ),
            ElevatedButton(
              onPressed: () {
                Navigator.pop(
                  dialogContext,
                  true,
                );
              },
              child: const Text(
                'Confirm',
              ),
            ),
          ],
        );
      },
    );

    if (shouldLogout != true) {
      return;
    }

    final prefs =
        await SharedPreferences.getInstance();

    await prefs.remove('token');

    if (!mounted) return;

    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(
        builder: (_) =>
            const LoginScreen(),
      ),
      (route) => false,
    );
  }

  void openComingSoon(
    String title,
  ) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '$title will be connected next.',
        ),
      ),
    );
  }

  Widget profileAction(
    IconData icon,
    String title, {
    VoidCallback? onTap,
  }) {
    return Card(
      margin: const EdgeInsets.only(
        bottom: 10,
      ),
      child: ListTile(
        leading: CircleAvatar(
          backgroundColor:
              Colors.deepPurple.shade50,
          child: Icon(
            icon,
            color: Colors.deepPurple,
          ),
        ),
        title: Text(
          title,
          style: const TextStyle(
            fontWeight: FontWeight.w600,
          ),
        ),
        trailing: const Icon(
          Icons.chevron_right,
        ),
        onTap: onTap ??
            () => openComingSoon(title),
      ),
    );
  }

  Widget statItem(
    String value,
    String label, {
    String? iconUrl,
  }) {
    return Expanded(
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (iconUrl != null && iconUrl.isNotEmpty)
                ClipOval(child: Image.network(iconUrl, width: 19, height: 19, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.workspace_premium, color: Color(0xFFFFD34D), size: 18)))
              else
                const Icon(Icons.workspace_premium, color: Color(0xFFFFD34D), size: 18),
              const SizedBox(width: 3),
              Text(
                value,
                style: const TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                  color: Color(0xFFFFD34D),
                ),
              ),
            ],
          ),
          const SizedBox(
            height: 4,
          ),
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }
  String countryFlag(String country) {
    const flags = {
      'Pakistan': '🇵🇰',
      'India': '🇮🇳',
      'United Arab Emirates': '🇦🇪',
      'United Kingdom': '🇬🇧',
      'Saudi Arabia': '🇸🇦',
      'Bangladesh': '🇧🇩',
      'Nepal': '🇳🇵',
      'Qatar': '🇶🇦',
      'Kuwait': '🇰🇼',
      'Oman': '🇴🇲',
      'Bahrain': '🇧🇭',
      'United States': '🇺🇸',
      'Canada': '🇨🇦',
      'Australia': '🇦🇺',
      'Germany': '🇩🇪',
      'France': '🇫🇷',
      'Turkey': '🇹🇷',
    };

    return flags[country] ?? '🌍';
  }
  @override
  Widget build(
    BuildContext context,
  ) {
    if (loading) {
      return const Center(
        child: CircularProgressIndicator(),
      );
    }

    final displayName =
        user?['display_name']
                ?.toString()
                .trim() ??
            '';

    final username =
        user?['username']
                ?.toString() ??
            'User';

    final name =
        displayName.isNotEmpty
            ? displayName
            : username;

    final uid =
        user?['public_uid']
                ?.toString() ??
            '';

    final avatarUrl =
        user?['avatar_url']
                ?.toString() ??
            '';

    final signature =
        user?['signature']
                ?.toString()
                .trim() ??
            '';

    final country =
        user?['country']
                ?.toString()
                .trim() ??
            '';

    final flag =
        country.isNotEmpty
            ? countryFlag(country)
            : '';
final gender =
    user?['gender']?.toString().trim() ?? '';
      
return RefreshIndicator(
  onRefresh: loadProfile,
  child: Container(
    decoration: const BoxDecoration(
      image: DecorationImage(
        image: AssetImage(
          'assets/Royal Blue and Gold Fantasy Stage.png',
        ),
        fit: BoxFit.cover,
        alignment: Alignment.topCenter,
      ),
    ),
    child: ListView(
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(
        10,
        62,
        10,
        2,
      ),
      children: [
          // ======================================================
          // TOP PROFILE
          // ======================================================

          Center(
            child: GestureDetector(
              onTap: openEditProfile,
              child: Stack(
                children: [
                  CircleAvatar(
                    radius: 58,
                    backgroundImage:
                        avatarUrl.isNotEmpty
                            ? NetworkImage(
                                avatarUrl,
                              )
                            : null,
                    child: avatarUrl.isEmpty
                        ? const Icon(
                            Icons.person,
                            size: 58,
                          )
                        : null,
                  ),
                  Positioned(
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding:
                          const EdgeInsets.all(
                        8,
                      ),
                      decoration:
                          const BoxDecoration(
                        color:
                            Colors.deepPurple,
                        shape:
                            BoxShape.circle,
                      ),
                      child: const Icon(
                        Icons.edit,
                        color: Colors.white,
                        size: 18,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(
            height: 6,
          ),

Center(
  child: Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Flexible(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedRainbowText(
              text: name,
              fontSize: 24,
              fontWeight: FontWeight.bold,
              boxHeight: 34,
            ),

if (gender.isNotEmpty) ...[
  const SizedBox(width: 5),
Container(
  width: 26,
  height: 26,
  decoration: BoxDecoration(
    color: gender.toLowerCase() == 'male'
        ? Colors.blue
        : Colors.pink,
    borderRadius: BorderRadius.circular(5),
  ),
  alignment: Alignment.center,
  child: Text(
    gender.toLowerCase() == 'male' ? '🚹' : '🚺',
    style: const TextStyle(
      fontSize: 19,
    ),
  ),
),

],

          ],
        ),
      ),
    ],
  ),
),

const SizedBox(height: 2),

          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
if (flag.isNotEmpty) ...[
  Text(
    flag,
    style: const TextStyle(fontSize: 20),
  ),
  const SizedBox(width: 6),
],
                const Text(
                  'UID: ',
                  style: TextStyle(
                    color: Colors.grey,
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                  ),
                ),
AnimatedRainbowText(
  text: uid.isEmpty ? '-------' : uid,
  fontSize: 15,
  fontWeight: FontWeight.bold,
  boxHeight: 23,
),
                if (uid.isNotEmpty) ...[
                  const SizedBox(width: 4),
                  InkWell(
                    borderRadius: BorderRadius.circular(18),
                    onTap: () async {
                      await Clipboard.setData(
                        ClipboardData(text: uid),
                      );
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('ID Copied Successfully!'),
                          duration: Duration(seconds: 1),
                        ),
                      );
                    },
                    child: const Padding(
                      padding: EdgeInsets.all(6),
                      child: Icon(
                        Icons.copy_rounded,
                        size: 20,
                        color: Color(0xFFFFD36A),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),

          if (signature.isNotEmpty) ...[
            const SizedBox(
              height: 5,
            ),
            Center(
              child: Text(
                signature,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.grey,
                  fontSize: 13,
                ),
              ),
            ),
          ],

          const SizedBox(
            height: 6,
          ),

          // ======================================================
          // WEALTH / CHARM / VIP
          // ======================================================

Card(
  color: const Color(0xB30A1B3D),
  elevation: 0,
  surfaceTintColor: Colors.transparent,
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(16),
    side: BorderSide(
      color: const Color(0xFFFFD36A).withOpacity(0.45),
      width: 1,
    ),
  ),
  child: Padding(
    padding: const EdgeInsets.symmetric(
      vertical: 6,
      horizontal: 8,
    ),
    child: Row(
      children: [
        statItem('Lv.${user?['wealth_level'] ?? user?['level'] ?? 1}', 'Wealth Level', iconUrl: user?['wealth_level_icon_url']?.toString()),
        Container(
          width: 1,
          height: 35,
          color: Colors.white24,
        ),
        statItem('Lv.${user?['charm_level'] ?? 1}', 'Charm Level', iconUrl: user?['charm_level_icon_url']?.toString()),
        Container(
          width: 1,
          height: 35,
          color: Colors.white24,
        ),
        statItem('VIP 0', 'VIP'),
      ],
    ),
  ),
),

          const SizedBox(
            height: 4,
          ),
            
 // ======================================================
// SOCIAL STATS
// ======================================================

Card(
  color: const Color(0xB30A1B3D),
  elevation: 0,
  surfaceTintColor: Colors.transparent,
  shape: RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(16),
    side: BorderSide(
      color: const Color(0xFFFFD36A).withOpacity(0.45),
      width: 1,
    ),
  ),
  child: Padding(
    padding: const EdgeInsets.symmetric(
      vertical: 6,
      horizontal: 4,
    ),
    child: Row(
      children: [
        // Following
        Expanded(
          child: InkWell(
            onTap: () {
              openComingSoon('Following');
            },
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 2,
              ),
              child: Column(
                children: [
                  const Text(
                    '0',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                        color: Color(0xFFFFD34D),
                    ),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Following',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Fans
        Expanded(
          child: InkWell(
            onTap: () {
              openComingSoon('Fans');
            },
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 2,
              ),
              child: Column(
                children: [
                  const Text(
                    '0',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFFFFD34D),
                    ),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Fans',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),

        // Gift Received - COINS ONLY
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 2,
            ),
            child: Column(
              children: [
                const Text(
                  '0',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFFFD34D),
                  ),
                ),
                const SizedBox(height: 5),
                const Text(
                  'Gift Received',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),

        // Gift Sent - COINS ONLY
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 2,
            ),
            child: Column(
              children: [
                const Text(
                  '0',
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFFFD34D),
                  ),
                ),
                const SizedBox(height: 5),
                const Text(
                  'Gift Sent',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 10,
                  ),
                ),
              ],
            ),
          ),
        ),

        // Visits
        Expanded(
          child: InkWell(
            onTap: () {
              openComingSoon('Visits');
            },
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 2,
              ),
              child: Column(
                children: [
                  const Text(
                    '0',
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFFFFD34D),
                    ),
                  ),
                  const SizedBox(height: 5),
                  const Text(
                    'Visits',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 11,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    ),
  ),
),

          // ======================================================
          // PROFILE FEATURES
          // ======================================================


LayoutBuilder(
  builder: (context, constraints) {
    final wheelWidth = constraints.maxWidth;
    final wheelHeight = 290.0;

    final buttonSize =
        (wheelWidth * 0.145).clamp(46.0, 54.0);
    final centerSize =
        (wheelWidth * 0.16).clamp(52.0, 60.0);

    final centerX = (wheelWidth - centerSize) / 2;
    final centerY = (wheelHeight - centerSize) / 2;

    // Circular wheel: 8 buttons around the VIP center.
    final radiusX = wheelWidth * 0.30;
    final radiusY = wheelHeight * 0.36;

    Widget wheelButton(
      IconData icon,
      String title,
      double angle,
    ) {
      final radians = angle * 3.141592653589793 / 180;

      final left = (wheelWidth / 2) +
          radiusX * _cosWheel(radians) -
          buttonSize / 2;

      final top = (wheelHeight / 2) +
          radiusY * _sinWheel(radians) -
          buttonSize / 2;

      return Positioned(
        left: left,
        top: top,
        width: buttonSize,
        height: buttonSize,
        child: GestureDetector(
          onTap: () {
            if (title == 'Wallet') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => MindoWalletScreen(token: widget.token),
              ));
            } else if (title == 'Mall') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => MindoMallScreen(token: widget.token),
              ));
            } else if (title == 'HONOR') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => const MindoHonorScreen(),
              ));
            } else if (title == 'Wealth Level') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => MindoWealthLevelScreen(token: widget.token),
              ));
            } else if (title == 'My Agency') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => const AgencyDirectoryScreen(),
              ));
            } else if (title == 'Settings') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => MindoSettingsScreen(token: widget.token, user: user ?? const {}),
              ));
            } else if (title == 'Feedback') {
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => MindoFeedbackScreen(token: widget.token, user: user ?? const {}),
              ));
            } else {
              openComingSoon(title);
            }
          },
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [
                  Color(0xFF1D4E89),
                  Color(0xFF102A56),
                  Color(0xFF08152E),
                ],
              ),
              border: Border.all(
                color: const Color(0xFFFFD36A),
                width: 1.5,
              ),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x66FFD36A),
                  blurRadius: 10,
                  spreadRadius: 1,
                ),
                BoxShadow(
                  color: Color(0x660080FF),
                  blurRadius: 12,
                  spreadRadius: 1,
                ),
              ],
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  color: const Color(0xFFFFD66B),
                  size: buttonSize * 0.34,
                ),
                const SizedBox(height: 2),
                Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 2),
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Text(
                      title,
                      maxLines: 1,
                      style: const TextStyle(
                        color: Colors.white,
                        fontWeight: FontWeight.bold,
                        fontSize: 10,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return SizedBox(
      height: wheelHeight,
      width: double.infinity,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: Center(
              child: Container(
                width: wheelWidth * 0.82,
                height: wheelWidth * 0.82,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: const Color(0xFFFFB52E)
                        .withOpacity(0.65),
                    width: 1.5,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x556690FF),
                      blurRadius: 16,
                      spreadRadius: 1,
                    ),
                  ],
                ),
              ),
            ),
          ),

          // Top, upper-right, lower-right, bottom,
          // lower-left, upper-left and the two side positions.
          wheelButton(
            Icons.account_balance_wallet,
            'Wallet',
            -90,
          ),
          wheelButton(Icons.shopping_bag, 'Mall', -45),
          wheelButton(Icons.star, 'Wealth Level', 0),
          wheelButton(Icons.military_tech, 'HONOR', 45),
          wheelButton(Icons.business, 'My Agency', 90),
          wheelButton(Icons.attach_money, 'My Income', 135),
          wheelButton(Icons.feedback, 'Feedback', 180),
          wheelButton(Icons.settings, 'Settings', 225),

          // VIP stays exactly at the wheel center.
          Positioned(
            left: centerX,
            top: centerY,
            width: centerSize,
            height: centerSize,
            child: GestureDetector(
              onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => MindoVipCenterScreen(token: widget.token),
              ),
            ),
              child: Container(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const RadialGradient(
                    colors: [
                      Color(0xFFFFD12A),
                      Color(0xFFFF2106),
                      Color(0xFFB0314B),
                    ],
                  ),
                  border: Border.all(
                    color: const Color(0xFFFFD36A),
                    width: 3,
                  ),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0xFFFF8A00),
                      blurRadius: 14,
                      spreadRadius: 2,
                    ),
                    BoxShadow(
                      color: Color(0xFFB000FF),
                      blurRadius: 16,
                      spreadRadius: 1,
                    ),
                  ],
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(
                      Icons.workspace_premium,
                      color: const Color(0xFFFFD36A),
                      size: centerSize * 0.34,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      'VIP',
                      style: TextStyle(
                        color: const Color(0xFFFFD36A),
                        fontSize: centerSize * 0.17,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  },
),

const SizedBox(height: 16),

          // ======================================================
          // LOGOUT
          // ======================================================

          SizedBox(
            height: 50,
            child: ElevatedButton.icon(
              onPressed: confirmLogout,
              icon: const Icon(Icons.logout),
              label: const Text('Logout'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF7B2CBF),
                foregroundColor: Colors.white,
                elevation: 5,
                side: const BorderSide(
                  color: Color(0xFFFFD36A),
                  width: 1.2,
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(16),
                ),
                textStyle: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 16,
                ),
              ),
            ),
          ),
                  ],
      ),
    ),
  );
}
}


// ============================================================
// MINDO MALL — PROPS SHOP + MY PROPS
// UI and confirmation flow are ready. Live purchases, inventory
// and transfers will be connected to the backend after restore.
// ============================================================


// ============================================================
// WEALTH / CHARM LEVEL CENTER
// ============================================================

class MindoWealthLevelScreen extends StatefulWidget {
  final String token;
  const MindoWealthLevelScreen({super.key, required this.token});

  @override
  State<MindoWealthLevelScreen> createState() => _MindoWealthLevelScreenState();
}

class _MindoWealthLevelScreenState extends State<MindoWealthLevelScreen> {
  int _tab = 0;
  bool _loading = true;
  String? _error;
  Map<String, dynamic> _progress = {};
  List<dynamic> _config = [];

  static const Color _purple = Color(0xFF9B35E8);
  static const Color _pink = Color(0xFFE66BFF);
  static const Color _gold = Color(0xFFFFD27A);
  static const Color _background = Color(0xFF100319);

  static const List<Map<String, dynamic>> _tiers = [
    {'label': '1–9', 'level': 1, 'color': Color(0xFF19C6C8)},
    {'label': '10–19', 'level': 10, 'color': Color(0xFFFFC928)},
    {'label': '20–29', 'level': 20, 'color': Color(0xFFFFA31A)},
    {'label': '30–39', 'level': 30, 'color': Color(0xFF159DFF)},
    {'label': '40–49', 'level': 40, 'color': Color(0xFF2875E8)},
    {'label': '50–59', 'level': 50, 'color': Color(0xFFFF654B)},
    {'label': '60–69', 'level': 60, 'color': Color(0xFFE83C55)},
    {'label': '70–79', 'level': 70, 'color': Color(0xFFD93664)},
    {'label': '80–89', 'level': 80, 'color': Color(0xFFFF477D)},
    {'label': '90–99', 'level': 90, 'color': Color(0xFF56D7E8)},
    {'label': '100–110', 'level': 100, 'color': Color(0xFFFFC33B)},
  ];

  @override
  void initState() {
    super.initState();
    _loadLevels();
  }

  Future<void> _loadLevels() async {
    if (mounted) setState(() { _loading = true; _error = null; });
    try {
      final results = await Future.wait([
        api.getLevelProgress(widget.token),
        api.getLevelConfig(widget.token),
      ]);
      if (!mounted) return;
      setState(() {
        _progress = Map<String, dynamic>.from(results[0]['levels'] ?? {});
        _config = List<dynamic>.from(results[1]['levels'] ?? []);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Level information is temporarily unavailable. It will load when the server is online.';
      });
    }
  }

  Map<String, dynamic> get _current {
    final key = _tab == 0 ? 'wealth' : 'charm';
    final raw = _progress[key];
    return raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{};
  }

  String get _type => _tab == 0 ? 'wealth' : 'charm';
  String get _title => _tab == 0 ? 'Wealth Level' : 'Charm Level';
  int _number(dynamic value, [int fallback = 0]) => value is num ? value.toInt() : int.tryParse('$value') ?? fallback;
  String _format(dynamic value) {
    final number = _number(value);
    return number.toString().replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (m) => ',');
  }

  @override
  Widget build(BuildContext context) {
    final level = _number(_current['level'], 1).clamp(1, 110).toInt();
    final value = _number(_current['value']);
    final nextLevel = _current['next_level'] == null ? null : _number(_current['next_level']);
    final remaining = _current['remaining'] == null ? null : _number(_current['remaining']);
    final progress = (_current['progress'] is num ? (_current['progress'] as num).toDouble() : 0.0).clamp(0.0, 1.0).toDouble();

    return Scaffold(
      backgroundColor: _background,
      appBar: AppBar(
        backgroundColor: const Color(0xFF16051F),
        elevation: 0,
        centerTitle: true,
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new, color: _pink), onPressed: () => Navigator.pop(context)),
        title: Text(_title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
        actions: [IconButton(onPressed: _loadLevels, icon: const Icon(Icons.refresh, color: Colors.white70))],
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF170022), Color(0xFF09010F), Color(0xFF21002D)]),
        ),
        child: Column(children: [
          Row(children: [
            _tabButton('Wealth Level', 0),
            _tabButton('Charm Level', 1),
          ]),
          Expanded(
            child: RefreshIndicator(
              color: _pink,
              onRefresh: _loadLevels,
              child: ListView(padding: const EdgeInsets.fromLTRB(16, 16, 16, 26), children: [
                _progressCard(level, value, nextLevel, remaining, progress),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(_error!, style: const TextStyle(color: Colors.orangeAccent, fontSize: 12), textAlign: TextAlign.center),
                ],
                const SizedBox(height: 18),
                _descriptionCard(),
                const SizedBox(height: 18),
                _tierTable(level),
                if (_loading) const Padding(padding: EdgeInsets.all(18), child: Center(child: CircularProgressIndicator(color: _pink))),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  Widget _tabButton(String label, int index) {
    final selected = _tab == index;
    return Expanded(child: InkWell(
      onTap: () => setState(() => _tab = index),
      child: Container(height: 58, alignment: Alignment.center,
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: selected ? _pink : Colors.transparent, width: 2.5))),
        child: Text(label, style: TextStyle(color: selected ? Colors.white : Colors.white54, fontSize: 16, fontWeight: selected ? FontWeight.w700 : FontWeight.w400)),
      ),
    ));
  }

  Widget _progressCard(int level, int value, int? nextLevel, int? remaining, double progress) {
    final iconUrl = _current['icon_url']?.toString();
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 20, 18, 22),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF7900B9), Color(0xFF310052), Color(0xFF160020)]),
        border: Border.all(color: const Color(0xFFB54AFF).withOpacity(.65)),
        boxShadow: [BoxShadow(color: _purple.withOpacity(.22), blurRadius: 20, spreadRadius: 2)],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(width: 76, height: 76, decoration: BoxDecoration(shape: BoxShape.circle, color: const Color(0xFFFFE8C2), border: Border.all(color: _gold, width: 2)), child: const Center(child: Text('😺', style: TextStyle(fontSize: 42)))),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [Text('LV.$level', style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.bold)), const SizedBox(width: 9), _levelPill(level, iconUrl)],),
            const SizedBox(height: 7),
            Text('${_tab == 0 ? 'Wealth' : 'Charm'} Value: ${_format(value)}', style: const TextStyle(color: Color(0xFFE8B7FF), fontSize: 16, fontWeight: FontWeight.w500)),
          ])),
        ]),
        const SizedBox(height: 26),
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text('LV.$level', style: const TextStyle(color: Color(0xFFE9C5FF), fontSize: 14)),
          Text(nextLevel == null ? 'MAX / CONFIG PENDING' : 'LV.$nextLevel', style: const TextStyle(color: Color(0xFFE9C5FF), fontSize: 14)),
        ]),
        const SizedBox(height: 9),
        ClipRRect(borderRadius: BorderRadius.circular(20), child: LinearProgressIndicator(value: progress, minHeight: 11, backgroundColor: Colors.white, valueColor: const AlwaysStoppedAnimation<Color>(_pink))),
        const SizedBox(height: 11),
        Center(child: Text(remaining == null ? 'Next level threshold will be set by Admin' : '${_format(remaining)} coins required for upgrade', style: const TextStyle(color: Color(0xFFE8B7FF), fontSize: 14), textAlign: TextAlign.center)),
      ]),
    );
  }

  Widget _levelPill(int level, String? iconUrl) {
    final tier = _tiers.lastWhere((t) => level >= (t['level'] as int), orElse: () => _tiers.first);
    final color = tier['color'] as Color;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), gradient: LinearGradient(colors: [color.withOpacity(.95), color.withOpacity(.55)]), border: Border.all(color: Colors.white70, width: .8)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (iconUrl != null && iconUrl.isNotEmpty) ClipOval(child: Image.network(iconUrl, width: 23, height: 23, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const Icon(Icons.workspace_premium, color: Colors.white, size: 21)))
        else const Icon(Icons.workspace_premium, color: Colors.white, size: 21),
        const SizedBox(width: 5), Text('$level', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Widget _descriptionCard() {
    final description = _tab == 0
      ? 'Wealth Level grows when you send gold-coin gifts. Every eligible coin spent on gifts adds to your Wealth Value. Your level badge updates automatically, and higher levels can unlock more dazzling room-entry effects.'
      : 'Charm Level grows when you receive gold-coin gifts. Every eligible coin received adds to your Charm Value. Your level badge updates automatically as your received-gift total increases.';
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(color: const Color(0xFF21002E).withOpacity(.94), borderRadius: BorderRadius.circular(22), border: Border.all(color: const Color(0xFF7B25B4).withOpacity(.7))),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [const Icon(Icons.workspace_premium, color: _pink, size: 22), const SizedBox(width: 7), Text('$_title Description', style: const TextStyle(color: Color(0xFFE5A5FF), fontSize: 18, fontWeight: FontWeight.w600))]),
        const SizedBox(height: 12),
        Text(description, style: const TextStyle(color: Color(0xFFE4B9F5), fontSize: 15, height: 1.55)),
        if (_tab == 0) ...[
          const SizedBox(height: 10),
          const Text('Higher Wealth Levels may unlock upgraded room-entry special effects.', style: TextStyle(color: Color(0xFFE4B9F5), fontSize: 14, height: 1.45)),
        ],
      ]),
    );
  }

  Widget _tierTable(int currentLevel) {
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 15, 12, 12),
      decoration: BoxDecoration(color: const Color(0xFF1A0328), borderRadius: BorderRadius.circular(24), border: Border.all(color: const Color(0xFF9B45D5), width: 1.3)),
      child: Column(children: [
        const Padding(padding: EdgeInsets.fromLTRB(12, 5, 12, 15), child: Row(children: [Expanded(child: Text('Level', textAlign: TextAlign.center, style: TextStyle(color: Color(0xFFEAC7FF), fontSize: 17, fontWeight: FontWeight.w600))), Expanded(child: Text('Icon', textAlign: TextAlign.center, style: TextStyle(color: Color(0xFFEAC7FF), fontSize: 17, fontWeight: FontWeight.w600)))])),
        for (int i = 0; i < _tiers.length; i++) ...[
          Divider(height: 1, color: const Color(0xFF71349B).withOpacity(.45)),
          _tierRow(_tiers[i], currentLevel),
        ],
      ]),
    );
  }

  Widget _tierRow(Map<String, dynamic> tier, int currentLevel) {
    final firstLevel = tier['level'] as int;
    final configRows = _config.where((item) => item is Map && item['level_type'] == _type && _number(item['level_number']) == firstLevel).toList();
    final iconUrl = configRows.isNotEmpty ? configRows.first['icon_url']?.toString() : null;
    final color = tier['color'] as Color;
    final isCurrentTier = currentLevel >= firstLevel && (firstLevel == 100 || currentLevel < firstLevel + 10);
    return Container(
      color: isCurrentTier ? _purple.withOpacity(.12) : Colors.transparent,
      padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 8),
      child: Row(children: [
        Expanded(child: Text(tier['label'].toString(), textAlign: TextAlign.center, style: TextStyle(color: isCurrentTier ? Colors.white : const Color(0xFFE7C8F6), fontSize: 16, fontWeight: isCurrentTier ? FontWeight.bold : FontWeight.normal))),
        Expanded(child: Center(child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
          decoration: BoxDecoration(borderRadius: BorderRadius.circular(18), gradient: LinearGradient(colors: [color, color.withOpacity(.65)]), border: Border.all(color: Colors.white54, width: .7)),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            if (iconUrl != null && iconUrl.isNotEmpty) ClipOval(child: Image.network(iconUrl, width: 24, height: 24, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const Icon(Icons.workspace_premium, color: Colors.white, size: 23)))
            else const Icon(Icons.workspace_premium, color: Colors.white, size: 15),
            const SizedBox(width: 7), Text('$firstLevel', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15)),
          ]),
        ))),
      ]),
    );
  }
}

// ============================================================
// HONOR / BADGE CENTER
// ============================================================

class MindoHonorScreen extends StatefulWidget {
  const MindoHonorScreen({super.key});

  @override
  State<MindoHonorScreen> createState() => _MindoHonorScreenState();
}

class _MindoHonorScreenState extends State<MindoHonorScreen> {
  int _category = 0;

  final List<Map<String, dynamic>> _badges = [
    {'name': 'Charm No 1', 'category': 'Achievement', 'owned': true, 'active': false},
    {'name': 'Wealth No 1', 'category': 'Achievement', 'owned': true, 'active': false},
    {'name': 'Popular Host', 'category': 'Achievement', 'owned': false, 'active': false},
    {'name': 'Top Gifter', 'category': 'Achievement', 'owned': false, 'active': false},
    {'name': 'Charm No 1', 'category': 'Activity', 'owned': true, 'active': false},
    {'name': 'Daily Active', 'category': 'Activity', 'owned': true, 'active': false},
    {'name': 'Room Star', 'category': 'Activity', 'owned': false, 'active': false},
    {'name': 'Social Star', 'category': 'Activity', 'owned': false, 'active': false},
  ];

  static const Color _pink = Color(0xFFFF168D);
  static const Color _purple = Color(0xFFB45AFF);
  static const Color _gold = Color(0xFFFFD76A);

  @override
  Widget build(BuildContext context) {
    final categoryName = _category == 0 ? 'Achievement' : 'Activity';
    final visible = _badges.where((b) => b['category'] == categoryName).toList();
    return Scaffold(
      backgroundColor: const Color(0xFF242424),
      appBar: AppBar(
        backgroundColor: const Color(0xFF303030),
        elevation: 0,
        centerTitle: true,
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new, color: _pink),
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text('Badge', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
      ),
      body: Column(
        children: [
          Row(children: [
            _categoryTab('Achievement Badges', 0),
            _categoryTab('Activity Badges', 1),
          ]),
          Expanded(
            child: GridView.builder(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
              itemCount: visible.length,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 2, crossAxisSpacing: 14, mainAxisSpacing: 16,
                childAspectRatio: 0.91,
              ),
              itemBuilder: (context, index) {
                final badge = visible[index];
                return _badgeCard(badge, showOwned: false);
              },
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(18, 8, 18, 18),
              child: SizedBox(
                width: double.infinity,
                height: 58,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: _purple,
                    foregroundColor: Colors.white,
                    shape: const StadiumBorder(),
                    elevation: 0,
                  ),
                  onPressed: _openMyBadges,
                  child: const Text('My Badges', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _categoryTab(String title, int index) {
    final selected = _category == index;
    return Expanded(
      child: InkWell(
        onTap: () => setState(() => _category = index),
        child: Container(
          height: 62,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: selected ? Colors.white : Colors.transparent, width: 3)),
          ),
          child: FittedBox(
            child: Text(title, style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: selected ? FontWeight.w600 : FontWeight.w400)),
          ),
        ),
      ),
    );
  }

  Widget _badgeCard(Map<String, dynamic> badge, {required bool showOwned}) {
    return Container(
      decoration: BoxDecoration(color: const Color(0xFF303030), borderRadius: BorderRadius.circular(25)),
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Expanded(child: Center(child: _badgeEmblem())),
          const SizedBox(height: 8),
          Text('${badge['name']}', textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w500)),
          if (showOwned) ...[
            const SizedBox(height: 8),
            Text(badge['active'] == true ? 'ACTIVE' : 'INACTIVE',
              style: TextStyle(color: badge['active'] == true ? const Color(0xFF72E6A1) : Colors.white60, fontSize: 11, fontWeight: FontWeight.bold)),
          ],
        ],
      ),
    );
  }

  Widget _badgeEmblem() {
    return Container(
      width: 118, height: 132,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: [BoxShadow(color: _gold.withOpacity(0.18), blurRadius: 18, spreadRadius: 2)],
      ),
      child: Stack(alignment: Alignment.center, children: [
        const Icon(Icons.workspace_premium, size: 112, color: Color(0xFFD8B45A)),
        Container(
          width: 57, height: 66,
          decoration: BoxDecoration(
            gradient: const LinearGradient(colors: [Color(0xFFFF3B24), Color(0xFFB90019)]),
            border: Border.all(color: const Color(0xFFFFE18A), width: 3),
            borderRadius: BorderRadius.circular(14),
          ),
          child: const Icon(Icons.shield, color: Colors.white24, size: 35),
        ),
        const Positioned(top: 0, child: Icon(Icons.workspace_premium, color: _gold, size: 30)),
      ]),
    );
  }

  void _openMyBadges() {
    Navigator.push(context, MaterialPageRoute(
      builder: (_) => MindoMyBadgesScreen(
        badges: _badges,
        onToggle: (badge, active) {
          setState(() => badge['active'] = active);
        },
      ),
    ));
  }
}

class MindoMyBadgesScreen extends StatefulWidget {
  final List<Map<String, dynamic>> badges;
  final void Function(Map<String, dynamic>, bool) onToggle;

  const MindoMyBadgesScreen({super.key, required this.badges, required this.onToggle});

  @override
  State<MindoMyBadgesScreen> createState() => _MindoMyBadgesScreenState();
}

class _MindoMyBadgesScreenState extends State<MindoMyBadgesScreen> {
  int _category = 0;

  @override
  Widget build(BuildContext context) {
    final categoryName = _category == 0 ? 'Achievement' : 'Activity';
    final owned = widget.badges.where((b) => b['category'] == categoryName && b['owned'] == true).toList();
    return Scaffold(
      backgroundColor: const Color(0xFF242424),
      appBar: AppBar(
        backgroundColor: const Color(0xFF303030), centerTitle: true, elevation: 0,
        leading: IconButton(icon: const Icon(Icons.arrow_back_ios_new, color: Color(0xFFFF168D)), onPressed: () => Navigator.pop(context)),
        title: const Text('My Badges', style: TextStyle(color: Colors.white)),
      ),
      body: Column(children: [
        Row(children: [
          _tab('Achievement Badges', 0),
          _tab('Activity Badges', 1),
        ]),
        Expanded(
          child: owned.isEmpty
            ? const Center(child: Text('No badges assigned yet', style: TextStyle(color: Colors.white70)))
            : ListView.separated(
                padding: const EdgeInsets.all(16),
                itemCount: owned.length,
                separatorBuilder: (_, __) => const SizedBox(height: 12),
                itemBuilder: (context, index) {
                  final badge = owned[index];
                  final active = badge['active'] == true;
                  return Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(color: const Color(0xFF303030), borderRadius: BorderRadius.circular(20)),
                    child: Row(children: [
                      SizedBox(width: 76, height: 82, child: _smallEmblem()),
                      const SizedBox(width: 12),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('${badge['name']}', style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w600)),
                        const SizedBox(height: 5),
                        Text(active ? 'Shown on public profile' : 'Not shown on public profile',
                          style: TextStyle(color: active ? const Color(0xFF72E6A1) : Colors.white60, fontSize: 12)),
                      ])),
                      ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: active ? const Color(0xFF555555) : const Color(0xFFB45AFF),
                          foregroundColor: Colors.white,
                          shape: const StadiumBorder(),
                        ),
                        onPressed: () {
                          setState(() => badge['active'] = !active);
                          widget.onToggle(badge, !active);
                        },
                        child: Text(active ? 'DEACTIVATE' : 'ACTIVE'),
                      ),
                    ]),
                  );
                },
              ),
        ),
      ]),
    );
  }

  Widget _tab(String title, int index) {
    final selected = _category == index;
    return Expanded(child: InkWell(
      onTap: () => setState(() => _category = index),
      child: Container(height: 58, alignment: Alignment.center,
        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: selected ? Colors.white : Colors.transparent, width: 3))),
        child: FittedBox(child: Text(title, style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: selected ? FontWeight.w600 : FontWeight.normal))),
      ),
    ));
  }

  Widget _smallEmblem() {
    return const Icon(Icons.workspace_premium, size: 70, color: Color(0xFFFFD76A));
  }
}

class MindoMallScreen extends StatefulWidget {
  final String token;

  const MindoMallScreen({super.key, required this.token});

  @override
  State<MindoMallScreen> createState() => _MindoMallScreenState();
}

class _MindoMallScreenState extends State<MindoMallScreen> {
  static const Color _bg = Color(0xFF090316);
  static const Color _panel = Color(0xFF19092D);
  static const Color _purple = Color(0xFF9D35E8);
  static const Color _pink = Color(0xFFFF2998);
  static const Color _gold = Color(0xFFFFD36A);

  final List<String> _categories = const [
    'Frame',
    'Entry',
    'Chat Bubble',
    'Unique ID',
  ];

  int _tab = 0; // 0 = Props, 1 = My Props
  String _category = 'Frame';
  int? _selectedProduct;

  // Temporary visual catalogue. These are demo products, not live store data.
  final List<Map<String, dynamic>> _products = [
    {'id': 1, 'name': 'Golden Wings', 'category': 'Frame', 'days': 100, 'price': 500, 'icon': Icons.workspace_premium_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 2, 'name': 'Rose Love', 'category': 'Frame', 'days': 100, 'price': 600, 'icon': Icons.favorite_rounded, 'owned': true, 'source': 'Purchased'},
    {'id': 3, 'name': 'Crystal Crown', 'category': 'Frame', 'days': 30, 'price': 300, 'icon': Icons.diamond_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 4, 'name': 'Blue Butterfly', 'category': 'Frame', 'days': 100, 'price': 500, 'icon': Icons.auto_awesome_rounded, 'owned': true, 'source': 'Event Reward'},
    {'id': 5, 'name': 'Royal Entrance', 'category': 'Entry', 'days': 30, 'price': 800, 'icon': Icons.flash_on_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 6, 'name': 'Love Entrance', 'category': 'Entry', 'days': 100, 'price': 1000, 'icon': Icons.favorite, 'owned': false, 'source': 'Shop'},
    {'id': 7, 'name': 'Neon Bubble', 'category': 'Chat Bubble', 'days': 30, 'price': 250, 'icon': Icons.chat_bubble_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 8, 'name': 'Royal Bubble', 'category': 'Chat Bubble', 'days': 100, 'price': 450, 'icon': Icons.forum_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 9, 'name': 'Golden ID', 'category': 'Unique ID', 'days': 100, 'price': 700, 'icon': Icons.badge_rounded, 'owned': false, 'source': 'Shop'},
    {'id': 10, 'name': 'Pink ID', 'category': 'Unique ID', 'days': 30, 'price': 350, 'icon': Icons.fingerprint_rounded, 'owned': false, 'source': 'Shop'},
  ];

  final Set<int> _activeIds = {2};

  List<Map<String, dynamic>> get _visibleProducts {
    return _products.where((p) {
      final matchesCategory = p['category'] == _category;
      final matchesTab = _tab == 0 || p['owned'] == true;
      return matchesCategory && matchesTab;
    }).toList();
  }

  void _message(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: const Color(0xFF35104F),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<bool> _confirmAction({
    required String title,
    required Map<String, dynamic> product,
    required String action,
    required String detail,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: _panel,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: BorderSide(color: _purple.withOpacity(0.8)),
        ),
        title: Text(
          title,
          style: const TextStyle(color: _gold, fontWeight: FontWeight.w900),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _productArtwork(product, size: 104),
            const SizedBox(height: 12),
            Text(
              '${product['name']}',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              'Validity: ${product['days']} Days',
              style: const TextStyle(color: Colors.white70),
            ),
            if (action == 'BUY') ...[
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Image.asset('assets/mindo_coin.png', width: 24, height: 24, fit: BoxFit.contain),
                  const SizedBox(width: 6),
                  Text('${product['price']} Coins', style: const TextStyle(color: _gold, fontWeight: FontWeight.w900, fontSize: 18)),
                ],
              ),
            ],
            const SizedBox(height: 10),
            Text(detail, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white60, fontSize: 12)),
          ],
        ),
        actionsAlignment: MainAxisAlignment.spaceBetween,
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('CANCEL', style: TextStyle(color: Colors.white70)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: _pink,
              foregroundColor: Colors.white,
              shape: const StadiumBorder(),
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(
              action == 'BUY'
                  ? 'CONFIRM BUY'
                  : action == 'USE'
                      ? 'CONFIRM ACTIVATE'
                      : action == 'DEACTIVATE'
                          ? 'CONFIRM DEACTIVATE'
                          : 'CONFIRM SEND',
            ),
          ),
        ],
      ),
    );
    return result == true;
  }

  Future<void> _buySelected() async {
    final matches = _visibleProducts;
    if (_selectedProduct == null) {
      _message('Please select a product first.');
      return;
    }
    final product = matches.firstWhere((p) => p['id'] == _selectedProduct);
    final confirmed = await _confirmAction(
      title: 'Confirm Purchase',
      product: product,
      action: 'BUY',
      detail: 'Coins will only be deducted after the secure store connection is enabled.',
    );
    if (confirmed && mounted) {
      _message('Purchase confirmation is ready. Live coin deduction will be connected after server restoration.');
    }
  }

  Future<void> _togglePropStatus(Map<String, dynamic> product) async {
    final id = product['id'] as int;
    final isActive = _activeIds.contains(id);

    final confirmed = await _confirmAction(
      title: isActive ? 'Deactivate Prop?' : 'Activate Prop?',
      product: product,
      action: isActive ? 'DEACTIVATE' : 'USE',
      detail: isActive
          ? 'This prop will be removed from your active profile display.'
          : 'This prop will be applied to your profile.',
    );

    if (!confirmed || !mounted) return;

    setState(() {
      if (isActive) {
        _activeIds.remove(id);
      } else {
        _activeIds.add(id);
      }
    });

    _message(isActive
        ? '${product['name']} has been deactivated.'
        : '${product['name']} has been activated.');
  }

  Future<void> _openSendSheet() async {
    if (_selectedProduct == null) {
      _message('Please select the prop you want to send first.');
      return;
    }
    final idController = TextEditingController();
    String? searchedId;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: _panel,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
      ),
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          return Padding(
            padding: EdgeInsets.fromLTRB(
              18, 20, 18, MediaQuery.of(context).viewInsets.bottom + 24,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Center(child: Container(width: 42, height: 4, decoration: BoxDecoration(color: Colors.white30, borderRadius: BorderRadius.circular(5)))),
                const SizedBox(height: 18),
                const Text('SEND PROP TO USER', style: TextStyle(color: _gold, fontSize: 19, fontWeight: FontWeight.w900)),
                const SizedBox(height: 8),
                const Text('Enter the receiver’s MINDO User ID', style: TextStyle(color: Colors.white70)),
                const SizedBox(height: 14),
                TextField(
                  controller: idController,
                  keyboardType: TextInputType.number,
                  style: const TextStyle(color: Colors.white),
                  decoration: InputDecoration(
                    hintText: 'Search by User ID',
                    hintStyle: const TextStyle(color: Colors.white38),
                    prefixIcon: const Icon(Icons.search, color: _purple),
                    filled: true,
                    fillColor: const Color(0xFF0D0619),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: const BorderSide(color: _purple)),
                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide(color: _purple.withOpacity(0.6))),
                  ),
                  onChanged: (_) => setSheetState(() => searchedId = null),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton.icon(
                    onPressed: () {
                      if (idController.text.trim().isEmpty) {
                        setSheetState(() => searchedId = '');
                      } else {
                        setSheetState(() => searchedId = idController.text.trim());
                      }
                    },
                    icon: const Icon(Icons.search),
                    label: const Text('SEARCH USER ID'),
                    style: ElevatedButton.styleFrom(backgroundColor: _purple, foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(vertical: 13)),
                  ),
                ),
                if (searchedId != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(13),
                    decoration: BoxDecoration(color: const Color(0xFF0D0619), borderRadius: BorderRadius.circular(14), border: Border.all(color: _pink.withOpacity(0.6))),
                    child: Text(
                      searchedId!.isEmpty
                          ? 'Please enter a valid User ID.'
                          : 'User lookup for ID $searchedId will be enabled when the server is restored. No item has been sent.',
                      style: const TextStyle(color: Colors.white70),
                    ),
                  ),
                ],
              ],
            ),
          );
        },
      ),
    );
    idController.dispose();
  }

  Widget _productArtwork(Map<String, dynamic> product, {double size = 132}) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const RadialGradient(colors: [Color(0xFF59118B), Color(0xFF19052D), Color(0xFF080312)]),
        border: Border.all(color: _gold, width: 2),
        boxShadow: const [
          BoxShadow(color: Color(0xAAE82DFF), blurRadius: 15, spreadRadius: 1),
          BoxShadow(color: Color(0x88FFB52E), blurRadius: 10),
        ],
      ),
      child: Icon(
        product['icon'] as IconData,
        size: size * 0.48,
        color: _gold,
        shadows: const [Shadow(color: _pink, blurRadius: 16)],
      ),
    );
  }

  Widget _categoryChip(String category) {
    final selected = _category == category;
    return Padding(
      padding: const EdgeInsets.only(right: 9),
      child: ChoiceChip(
        label: Text(category),
        selected: selected,
        onSelected: (_) => setState(() {
          _category = category;
          _selectedProduct = null;
        }),
        selectedColor: _purple,
        backgroundColor: const Color(0xFF28113D),
        labelStyle: TextStyle(color: selected ? Colors.white : Colors.white70, fontWeight: FontWeight.bold),
        side: BorderSide(color: selected ? _gold : _purple.withOpacity(0.55)),
        shape: const StadiumBorder(),
      ),
    );
  }

  Widget _productCard(Map<String, dynamic> product) {
    final id = product['id'] as int;
    final selected = _selectedProduct == id;
    final owned = product['owned'] == true;
    return GestureDetector(
      onTap: () => setState(() => _selectedProduct = id),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        decoration: BoxDecoration(
          color: const Color(0xE8170928),
          borderRadius: BorderRadius.circular(19),
          border: Border.all(color: selected ? _gold : _purple.withOpacity(0.65), width: selected ? 2 : 1),
          boxShadow: selected ? const [BoxShadow(color: Color(0x66FFB52E), blurRadius: 13)] : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 10, 10, 5),
              child: Row(
                children: [
                  Expanded(child: Text('${product['days']} Days', style: const TextStyle(color: Color(0xFFD9A6FF), fontSize: 12, fontWeight: FontWeight.bold))),
                  if (owned) Icon(Icons.verified_rounded, color: _gold, size: 16),
                ],
              ),
            ),
            Expanded(
              child: Center(child: _productArtwork(product, size: 116)),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: Text('${product['name']}', maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13)),
            ),
            const SizedBox(height: 7),
            Container(
              margin: const EdgeInsets.fromLTRB(7, 0, 7, 8),
              padding: const EdgeInsets.symmetric(vertical: 8),
              decoration: BoxDecoration(
                gradient: const LinearGradient(colors: [Color(0xFF7618B7), Color(0xFFB044F0)]),
                borderRadius: BorderRadius.circular(12),
              ),
              child: _tab == 0
                  ? Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Image.asset('assets/mindo_coin.png', width: 18, height: 18, fit: BoxFit.contain),
                      const SizedBox(width: 5),
                      Text('${product['price']}', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900)),
                    ])
                  : GestureDetector(
                      onTap: () => _togglePropStatus(product),
                      child: Text(
                        _activeIds.contains(id) ? 'DEACTIVATE' : 'ACTIVATE',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 12),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final products = _visibleProducts;
    return Scaffold(
      backgroundColor: _bg,
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF30064B), _bg, Color(0xFF10051D)]),
        ),
        child: SafeArea(
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 8, 14, 10),
                child: Row(
                  children: [
                    IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.arrow_back_ios_new_rounded, color: _gold)),
                    const Expanded(child: Column(children: [
                      Text('MINDO', style: TextStyle(color: _gold, fontSize: 21, fontWeight: FontWeight.w900, letterSpacing: 2)),
                      Text('VOICE CHAT', style: TextStyle(color: Color(0xFFD9A6FF), fontSize: 10, fontWeight: FontWeight.bold, letterSpacing: 3)),
                    ])),
                    Image.asset('assets/mindo_coin.png', width: 24, height: 24, fit: BoxFit.contain),
                    const SizedBox(width: 5),
                    const Text('—', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 16)),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 18),
                child: Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(color: const Color(0xFF0D0619), borderRadius: BorderRadius.circular(30), border: Border.all(color: _purple)),
                  child: Row(children: [
                    Expanded(child: _topTab('Props', 0)),
                    Expanded(child: _topTab('My Props', 1)),
                  ]),
                ),
              ),
              const SizedBox(height: 13),
              Container(
                width: 74, height: 74,
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: _pink, width: 2.5), boxShadow: const [BoxShadow(color: _pink, blurRadius: 16)]),
                child: const CircleAvatar(backgroundColor: Color(0xFF260B3D), child: Icon(Icons.person_rounded, color: _gold, size: 40)),
              ),
              const SizedBox(height: 13),
              SizedBox(
                height: 43,
                child: ListView(
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  scrollDirection: Axis.horizontal,
                  children: _categories.map(_categoryChip).toList(),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: products.isEmpty
                    ? Center(child: Text(_tab == 0 ? 'No products in this category yet.' : 'No owned items in this category yet.', style: const TextStyle(color: Colors.white70)))
                    : GridView.builder(
                        padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                        itemCount: products.length,
                        gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, crossAxisSpacing: 12, mainAxisSpacing: 12, childAspectRatio: 0.76),
                        itemBuilder: (_, index) => _productCard(products[index]),
                      ),
              ),
              Container(
                padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                decoration: BoxDecoration(color: const Color(0xF5090316), border: Border(top: BorderSide(color: _purple.withOpacity(0.5)))),
                child: _tab == 0
                    ? Row(children: [
                        Expanded(child: _bottomAction('Send', Icons.card_giftcard_rounded, _purple, _openSendSheet)),
                        const SizedBox(width: 12),
                        Expanded(child: _bottomAction('Buy', Icons.shopping_bag_rounded, _pink, _buySelected)),
                      ])
                    : Center(child: SizedBox(width: 190, child: _bottomAction('Send', Icons.card_giftcard_rounded, _purple, _openSendSheet))),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _topTab(String label, int index) {
    final selected = _tab == index;
    return GestureDetector(
      onTap: () => setState(() {
        _tab = index;
        _selectedProduct = null;
      }),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(vertical: 11),
        decoration: BoxDecoration(
          gradient: selected ? const LinearGradient(colors: [_purple, Color(0xFFCE35C9)]) : null,
          borderRadius: BorderRadius.circular(25),
        ),
        child: Text(label, textAlign: TextAlign.center, style: TextStyle(color: selected ? Colors.white : Colors.white70, fontWeight: FontWeight.bold)),
      ),
    );
  }

  Widget _bottomAction(String label, IconData icon, Color color, VoidCallback onTap) {
    return SizedBox(
      height: 48,
      child: ElevatedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 20),
        label: Text(label.toUpperCase(), style: const TextStyle(fontWeight: FontWeight.w900, letterSpacing: 1)),
        style: ElevatedButton.styleFrom(
          backgroundColor: color,
          foregroundColor: Colors.white,
          elevation: 8,
          shadowColor: color.withOpacity(0.6),
          shape: const StadiumBorder(),
        ),
      ),
    );
  }
}


// ============================================================
// PUBLIC PROFILE SCREEN
// ============================================================

class PublicProfileScreen extends StatefulWidget {
  final Map<String, dynamic> user;
  final String token;

  const PublicProfileScreen({super.key, required this.user, required this.token});

  @override
  State<PublicProfileScreen> createState() => _PublicProfileScreenState();
}

class _PublicProfileScreenState extends State<PublicProfileScreen> {

  static const Color _pink = Color(0xFFF12D86);
  static const Color _purple = Color(0xFFB95BE8);
  static const Color _ink = Color(0xFF17151B);
  static const Color _page = Color(0xFFF5F3F8);

  bool _loadingAction = false;
  bool _following = false;
  bool _followLoaded = false;
  int _fansCount = 0;
  int _followingCount = 0;
  String get _targetId => (widget.user['id'] ?? widget.user['user_id'] ?? '').toString();

  @override
  void initState() {
    super.initState();
    _fansCount = int.tryParse((widget.user['fans_count'] ?? widget.user['follower_count'] ?? 0).toString()) ?? 0;
    _followingCount = int.tryParse((widget.user['following_count'] ?? widget.user['follow_count'] ?? 0).toString()) ?? 0;
    _loadFollowStatus();
  }

  Future<void> _loadFollowStatus() async {
    if (_targetId.isEmpty) return;
    try {
      final result = await api.getFollowStatus(widget.token, _targetId);
      if (mounted) setState(() {
        _following = result['following'] == true; _followLoaded = true;
        _fansCount = int.tryParse((result['fans_count'] ?? _fansCount).toString()) ?? _fansCount;
        _followingCount = int.tryParse((result['following_count'] ?? _followingCount).toString()) ?? _followingCount;
      });
    } catch (_) { if (mounted) setState(() => _followLoaded = true); }
  }

  Future<void> _trackUser() async {
    if (_loadingAction) return;
    setState(() => _loadingAction = true);
    try {
      final result = await api.getTrackedRoom(widget.token, _targetId);
      final room = Map<String, dynamic>.from(result['room'] ?? {});
      if (room.isEmpty || room['id'] == null) { _message(context, 'User is not in a room right now.'); return; }
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(
        token: widget.token, roomId: room['id'].toString(),
        roomName: (room['name'] ?? 'Voice Room').toString(),
        seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10,
        ownerPublicUid: (room['owner_public_uid'] ?? '').toString(),
        coverImageUrl: room['cover_image_url']?.toString(),
      )));
    } catch (e) { _message(context, e.toString().replaceFirst('Exception: ', '')); }
    finally { if (mounted) setState(() => _loadingAction = false); }
  }

  Future<void> _openOwnerRoom() async {
    if (_loadingAction) return;
    setState(() => _loadingAction = true);
    try {
      final rooms = await api.getRooms(widget.token);
      Map<String, dynamic>? room;
      for (final rawRoom in rooms) {
        if (rawRoom is Map && (rawRoom['owner_id'] ?? rawRoom['user_id'] ?? '').toString() == _targetId) {
          room = Map<String, dynamic>.from(rawRoom);
          break;
        }
      }
      if (room == null) { _message(context, 'User has not created a room.'); return; }
      if (!mounted) return;
      Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(
        token: widget.token, roomId: room!['id'].toString(),
        roomName: (room['name'] ?? 'Voice Room').toString(),
        seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10,
        ownerPublicUid: (room['owner_public_uid'] ?? '').toString(),
        coverImageUrl: room['cover_image_url']?.toString(),
      )));
    } catch (e) { _message(context, e.toString().replaceFirst('Exception: ', '')); }
    finally { if (mounted) setState(() => _loadingAction = false); }
  }

  Future<void> _toggleFollow() async {
    try {
      final result = await api.toggleFollow(widget.token, _targetId);
      if (!mounted) return;
      setState(() {
        _following = result['following'] == true; _followLoaded = true;
        _fansCount = int.tryParse((result['fans_count'] ?? _fansCount).toString()) ?? _fansCount;
        _followingCount = int.tryParse((result['following_count'] ?? _followingCount).toString()) ?? _followingCount;
      });
      _message(context, _following ? 'Following' : 'Unfollowed');
    } catch (e) { _message(context, e.toString().replaceFirst('Exception: ', '')); }
  }

  void _openChat() {
    Navigator.push(context, MaterialPageRoute(builder: (_) => PrivateChatScreen(
      token: widget.token, userId: _targetId, userName: _text(['display_name', 'username'], 'User'),
      avatarUrl: _text(['avatar_url', 'avatar']),
    )));
  }

  String _text(List<String> keys, [String fallback = '']) {
    for (final key in keys) {
      final value = widget.user[key];
      if (value != null && value.toString().trim().isNotEmpty) {
        return value.toString().trim();
      }
    }
    return fallback;
  }

  int _number(List<String> keys) {
    for (final key in keys) {
      final value = widget.user[key];
      if (value is num) return value.toInt();
      final parsed = int.tryParse(value?.toString() ?? '');
      if (parsed != null) return parsed;
    }
    return 0;
  }

  List<dynamic> _items(List<String> keys) {
    for (final key in keys) {
      final value = widget.user[key];
      if (value is List) return value;
    }
    return const [];
  }

  bool get _isAgencyOwner => widget.user['is_current_user'] == true ||
      widget.user['is_me'] == true || widget.user['is_agency_owner'] == true;

  void _message(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  void _openCollection(BuildContext context, String title, List<dynamic> items,
      {IconData emptyIcon = Icons.workspace_premium_rounded}) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: _page,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 42, height: 4, decoration: BoxDecoration(
              color: Colors.black26, borderRadius: BorderRadius.circular(8))),
            const SizedBox(height: 16),
            Text(title, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w800, color: _ink)),
            const SizedBox(height: 16),
            if (items.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 32),
                child: Column(children: [
                  Icon(emptyIcon, size: 48, color: _purple),
                  const SizedBox(height: 10),
                  const Text('No items to display yet', style: TextStyle(color: Colors.black54)),
                ]),
              )
            else
              Flexible(
                child: GridView.builder(
                  shrinkWrap: true,
                  itemCount: items.length,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 3, crossAxisSpacing: 10, mainAxisSpacing: 10,
                    childAspectRatio: .82),
                  itemBuilder: (context, index) {
                    final raw = items[index];
                    final item = raw is Map ? Map<String, dynamic>.from(raw) : <String, dynamic>{'name': raw.toString()};
                    final label = (item['name'] ?? item['title'] ?? item['label'] ?? 'Item').toString();
                    final image = (item['image_url'] ?? item['icon_url'] ?? item['image'] ?? '').toString();
                    final count = item['count'] ?? item['quantity'];
                    return Container(
                      padding: const EdgeInsets.all(9),
                      decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: _purple.withOpacity(.18))),
                      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                        Expanded(child: image.isNotEmpty
                          ? Image.network(image, fit: BoxFit.contain,
                              errorBuilder: (_, __, ___) => Icon(emptyIcon, size: 42, color: _purple))
                          : Icon(emptyIcon, size: 42, color: _purple)),
                        const SizedBox(height: 6),
                        Text(label, maxLines: 2, overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700)),
                        if (count != null) Text('x$count', style: const TextStyle(fontSize: 10, color: Colors.black54)),
                        if (item['active'] == true || item['equipped'] == true)
                          const Text('Equipped', style: TextStyle(fontSize: 10, color: Colors.green, fontWeight: FontWeight.bold)),
                      ]),
                    );
                  },
                ),
              ),
          ]),
        ),
      ),
    );
  }

  Widget _stat(String value, String label) => Expanded(
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      Text(value, style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w700)),
      const SizedBox(height: 4),
      Text(label, textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
    ]),
  );

  Widget _collectionButton(BuildContext context, String label, IconData icon,
      List<dynamic> items, Color color) => InkWell(
    borderRadius: BorderRadius.circular(14),
    onTap: () => _openCollection(context, label, items, emptyIcon: icon),
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
      child: Column(children: [
        Icon(icon, size: 29, color: color),
        const SizedBox(height: 6),
        Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800, color: _ink)),
      ]),
    ),
  );

  Widget _bottomAction(BuildContext context, String label, IconData icon,
      Color color, VoidCallback onTap) => Expanded(
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3),
      child: SizedBox(height: 48, child: ElevatedButton.icon(
        onPressed: onTap, icon: Icon(icon, size: 17),
        label: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
        style: ElevatedButton.styleFrom(backgroundColor: color, foregroundColor: Colors.white,
          elevation: 3, padding: const EdgeInsets.symmetric(horizontal: 5),
          shape: const StadiumBorder()),
      )),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final name = _text(['display_name', 'username'], 'User');
    final uid = _text(['public_uid', 'uid', 'user_id'], '------');
    final avatar = _text(['avatar_url', 'avatar']);
    final agencyName = _text(['agency_name'], 'No Agency');
    final agencyDp = _text(['agency_dp', 'agency_avatar_url', 'agency_image']);
    final agencyId = _text(['agency_uid', 'agency_id'], '--');
    final agencyMembers = _number(['agency_total_members', 'agency_members_count', 'total_agency_members']);
    final receivedGifts = _items(['received_gifts', 'gift_received_items', 'gifts_received']);
    final vips = _items(['owned_vips', 'vip_items', 'achieved_vips']);
    final entries = _items(['entry_effects', 'owned_entry_effects', 'achieved_entry_effects']);
    final frames = _items(['owned_frames', 'profile_frames', 'achieved_frames']);
    final honors = _items(['honor_badges', 'honors', 'earned_badges']);
    final signature = _text(['signature']);

    return Scaffold(
      backgroundColor: _page,
      appBar: AppBar(
        backgroundColor: _ink, surfaceTintColor: _ink, elevation: 0,
        leading: IconButton(icon: const Icon(Icons.arrow_back, color: _pink), onPressed: () => Navigator.pop(context)),
        title: const Text('Public Profile', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
        centerTitle: true,
        actions: [PopupMenuButton<String>(icon: const Icon(Icons.menu, color: _purple),
          onSelected: (value) => _message(context, value == 'Report' ? 'Report option selected' : 'Blacklist option selected'),
          itemBuilder: (_) => const [PopupMenuItem(value: 'Report', child: Text('Report')),
            PopupMenuItem(value: 'Blacklist', child: Text('Blacklist'))])],
      ),
      body: Stack(children: [
        ListView(padding: const EdgeInsets.only(bottom: 86), children: [
          Container(color: _ink, padding: const EdgeInsets.fromLTRB(20, 18, 20, 20), child: Column(children: [
            Row(children: [
              Container(width: 104, height: 104, padding: const EdgeInsets.all(5),
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: const Color(0xFFFFC75A), width: 3),
                  boxShadow: [BoxShadow(color: _pink.withOpacity(.35), blurRadius: 14)]),
                child: CircleAvatar(backgroundColor: const Color(0xFF34243D),
                  backgroundImage: avatar.isNotEmpty ? NetworkImage(avatar) : null,
                  child: avatar.isEmpty ? const Icon(Icons.person, size: 48, color: Colors.white) : null)),
              const SizedBox(width: 16),
              Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white, fontSize: 23, fontWeight: FontWeight.w800)),
                const SizedBox(height: 8),
                Container(padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 5),
                  decoration: BoxDecoration(gradient: const LinearGradient(colors: [_purple, Color(0xFFD16BEA)]), borderRadius: BorderRadius.circular(20)),
                  child: Text('ID: $uid', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold))),
                const SizedBox(height: 8),
                Row(children: [
                  _levelPill('W ${_text(['wealth_level'], '1')}', const Color(0xFFFFA21A)),
                  const SizedBox(width: 8),
                  _levelPill('C ${_text(['charm_level'], '1')}', const Color(0xFF21C5D7)),
                ]),
              ])),
            ]),
            if (signature.isNotEmpty) Padding(padding: const EdgeInsets.only(top: 10),
              child: Align(alignment: Alignment.centerLeft, child: Text(signature, style: const TextStyle(color: Colors.white70)))),
            const SizedBox(height: 24),
            Row(children: [
              _stat('$_followingCount', 'Follow'),
              _stat('$_fansCount', 'Fans'),
              _stat('${_number(['gift_received', 'gift_received_count', 'gift_count'])}', 'Gift Received'),
              _stat('${_number(['gift_sent', 'gift_sent_count', 'gift_count_2'])}', 'Gift Sent'),
              _stat('${_number(['visit_count', 'visits'])}', 'Visits'),
            ]),
          ])),
          Padding(padding: const EdgeInsets.fromLTRB(18, 18, 18, 0), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [Container(width: 5, height: 34, decoration: BoxDecoration(gradient: const LinearGradient(colors: [_pink, _purple]), borderRadius: BorderRadius.circular(8))),
              const SizedBox(width: 10), const Text('Agency', style: TextStyle(fontSize: 21, fontWeight: FontWeight.w900, color: _ink))]),
            const SizedBox(height: 12),
            Container(padding: const EdgeInsets.all(14), decoration: BoxDecoration(
              gradient: const LinearGradient(colors: [Color(0xFFD36BEA), Color(0xFFB77CF4)]), borderRadius: BorderRadius.circular(22),
              boxShadow: [BoxShadow(color: _purple.withOpacity(.18), blurRadius: 12, offset: const Offset(0, 5))]),
              child: Row(children: [
                CircleAvatar(radius: 35, backgroundColor: Colors.white.withOpacity(.8),
                  backgroundImage: agencyDp.isNotEmpty ? NetworkImage(agencyDp) : null,
                  child: agencyDp.isEmpty ? const Icon(Icons.business, size: 35, color: _purple) : null),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(agencyName, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 5),
                  Text('Agency ID: $agencyId', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 5),
                  Text('Total Members: $agencyMembers', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                ])),
                if (_isAgencyOwner) IconButton(tooltip: 'Manage agency', onPressed: () => _message(context, 'Agency management will open here'),
                  icon: const Icon(Icons.settings, color: Colors.white)),
              ])),
            const SizedBox(height: 22),
            Row(children: [
              Expanded(child: _collectionButton(context, 'Gifts', Icons.card_giftcard_rounded, receivedGifts, _pink)),
              Expanded(child: _collectionButton(context, 'VIP', Icons.workspace_premium_rounded, vips, _purple)),
              Expanded(child: _collectionButton(context, 'Entry', Icons.auto_awesome_rounded, entries, _pink)),
              Expanded(child: _collectionButton(context, 'Frames', Icons.crop_free_rounded, frames, _purple)),
              Expanded(child: _collectionButton(context, 'Honor', Icons.military_tech_rounded, honors, const Color(0xFFD69B22))),
            ]),
          ])),
        ]),
        Positioned(left: 8, right: 8, bottom: 12, child: Row(children: [
          _bottomAction(context, 'Track', Icons.home_filled, _purple, _trackUser),
          _bottomAction(context, 'Room', Icons.chat_bubble_rounded, const Color(0xFF8DDB00), _openOwnerRoom),
          _bottomAction(context, _followLoaded && _following ? 'Following' : 'Follow', Icons.star_rounded, _pink, _toggleFollow),
          _bottomAction(context, 'Chat', Icons.chat_bubble_outline, const Color(0xFF08BEDB), _openChat),
        ])),
      ]),
    );
  }

  Widget _levelPill(String text, Color color) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(18)),
    child: Text(text, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 12)),
  );
}

// ============================================================
// PRIVATE ONE-TO-ONE CHAT
// ============================================================
class PrivateChatScreen extends StatefulWidget {
  final String token;
  final String userId;
  final String userName;
  final String avatarUrl;
  const PrivateChatScreen({super.key, required this.token, required this.userId, required this.userName, required this.avatarUrl});
  @override State<PrivateChatScreen> createState() => _PrivateChatScreenState();
}

class _PrivateChatScreenState extends State<PrivateChatScreen> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scroll = ScrollController();
  List<Map<String, dynamic>> _messages = [];
  bool _loading = true;
  bool _sending = false;
  @override void initState() { super.initState(); _load(); }
  @override void dispose() { _controller.dispose(); _scroll.dispose(); super.dispose(); }
  Future<void> _load() async {
    try {
      final data = await api.getChatMessages(widget.token, widget.userId);
      final rows = (data['messages'] ?? data['history'] ?? []) as List;
      if (!mounted) return;
      setState(() { _messages = rows.map((e) => Map<String, dynamic>.from(e)).toList(); _loading = false; });
      WidgetsBinding.instance.addPostFrameCallback((_) { if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent); });
    } catch (e) { if (mounted) setState(() => _loading = false); }
  }
  Future<void> _send() async {
    final body = _controller.text.trim(); if (body.isEmpty || _sending) return;
    setState(() => _sending = true);
    try { await api.sendChatMessage(widget.token, widget.userId, body); _controller.clear(); await _load(); }
    catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ', '')))); }
    finally { if (mounted) setState(() => _sending = false); }
  }
  @override Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Row(children: [CircleAvatar(radius: 17, backgroundImage: widget.avatarUrl.isNotEmpty ? NetworkImage(widget.avatarUrl) : null, child: widget.avatarUrl.isEmpty ? const Icon(Icons.person) : null), const SizedBox(width: 10), Expanded(child: Text(widget.userName, overflow: TextOverflow.ellipsis))])),
    body: Column(children: [Expanded(child: _loading ? const Center(child: CircularProgressIndicator()) : RefreshIndicator(onRefresh: _load, child: ListView.builder(controller: _scroll, padding: const EdgeInsets.all(12), itemCount: _messages.length, itemBuilder: (_, i) { final m = _messages[i]; final mine = m['sender_id']?.toString() != widget.userId; final text = (m['body'] ?? m['message'] ?? '').toString(); return Align(alignment: mine ? Alignment.centerRight : Alignment.centerLeft, child: Container(margin: const EdgeInsets.symmetric(vertical: 4), padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9), constraints: const BoxConstraints(maxWidth: 290), decoration: BoxDecoration(color: mine ? const Color(0xFF8C55C7) : const Color(0xFFEDE8F3), borderRadius: BorderRadius.circular(16)), child: Text(text, style: TextStyle(color: mine ? Colors.white : Colors.black87)))); }))), SafeArea(child: Padding(padding: const EdgeInsets.all(10), child: Row(children: [Expanded(child: TextField(controller: _controller, minLines: 1, maxLines: 4, decoration: const InputDecoration(hintText: 'Message...', border: OutlineInputBorder()))), const SizedBox(width: 8), IconButton(onPressed: _sending ? null : _send, icon: const Icon(Icons.send_rounded, color: Color(0xFF8C55C7)))]))) ]));
}

// ============================================================
// EDIT PROFILE SCREEN
// ============================================================

class EditProfileScreen
    extends StatefulWidget {
  final String token;
  final Map<String, dynamic> user;

  const EditProfileScreen({
    super.key,
    required this.token,
    required this.user,
  });

  @override
  State<EditProfileScreen> createState() =>
      _EditProfileScreenState();
}

class _EditProfileScreenState
    extends State<EditProfileScreen> {
  late final TextEditingController
      nameController;

  late final TextEditingController
      signatureController;

  String birthday = '';
  String country = '';
  String gender = '';

  String currentAvatarUrl = '';

  final ImagePicker _picker =
      ImagePicker();

  XFile? selectedImage;

  bool saving = false;
  bool _isPickingProfileImage = false;

  final List<String> countries = const [
    'Pakistan',
    'India',
    'United Arab Emirates',
    'United Kingdom',
    'Saudi Arabia',
    'Bangladesh',
    'Nepal',
    'Qatar',
    'Kuwait',
    'Oman',
    'Bahrain',
    'United States',
    'Canada',
    'Australia',
    'Germany',
    'France',
    'Turkey',
  ];

  final List<String> genders = const [
    'Male',
    'Female',
  ];

  @override
  void initState() {
    super.initState();

    final displayName =
        widget.user['display_name']
                ?.toString()
                .trim() ??
            '';

    final username =
        widget.user['username']
                ?.toString() ??
            '';

    nameController =
        TextEditingController(
      text: displayName.isNotEmpty
          ? displayName
          : username,
    );

    signatureController =
        TextEditingController(
      text: widget.user['signature']
              ?.toString() ??
          '',
    );

    birthday =
        widget.user['birthday']
                ?.toString() ??
            '';

    country =
        widget.user['country']
                ?.toString() ??
            '';

    gender =
        widget.user['gender']
                ?.toString() ??
            '';

    currentAvatarUrl =
        widget.user['avatar_url']
                ?.toString() ??
            '';

    // Android may recreate the activity while the system photo picker is open.
    // Recover the selected image when Edit Profile is restored.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _recoverLostProfileImage();
    });
  }

  Future<void> _recoverLostProfileImage() async {
    try {
      final response = await _picker.retrieveLostData();
      if (response.isEmpty) return;
      if (response.exception != null) {
        debugPrint('MINDO lost profile image error: ${response.exception}');
        return;
      }
      final files = response.files;
      if (files == null || files.isEmpty || !mounted) return;

      final recovered = await _cropMindoDpSquare(context, files.first);
      if (recovered == null || !mounted) return;
      setState(() => selectedImage = recovered);
    } catch (e, stack) {
      debugPrint('MINDO profile image recovery failed: $e');
      debugPrintStack(stackTrace: stack);
    }
  }

  @override
  void dispose() {
    nameController.dispose();
    signatureController.dispose();
    super.dispose();
  }

  // ==========================================================
  // IMAGE PICKER
  // ==========================================================

  Future<void> pickProfileImage(
    ImageSource source,
  ) async {
    if (_isPickingProfileImage) return;
    _isPickingProfileImage = true;

    try {
      if (source == ImageSource.camera) {
        final status = await Permission.camera.request();
        if (!status.isGranted) {
          if (!mounted) return;
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                status.isPermanentlyDenied
                    ? 'Camera access is disabled. Enable it in app settings.'
                    : 'Allow camera access to take a profile photo.',
              ),
            ),
          );
          if (status.isPermanentlyDenied) {
            await openAppSettings();
          }
          return;
        }
      }

      final image = await _picker.pickImage(
        source: source,
        imageQuality: 80,
        maxWidth: 1200,
        maxHeight: 1200,
      );

      if (image == null || !mounted) return;

      final croppedImage = await _cropMindoDpSquare(context, image);
      if (croppedImage == null || !mounted) return;

      setState(() {
        selectedImage = croppedImage;
      });
    } catch (e, stack) {
      debugPrint('MINDO profile DP selection failed: $e');
      debugPrintStack(stackTrace: stack);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Unable to select profile photo: $e')),
      );
    } finally {
      _isPickingProfileImage = false;
    }
  }

  // ==========================================================
  // IMAGE OPTIONS
  // ==========================================================

  void showImageOptions() {
    showModalBottomSheet(
      context: context,
      builder: (context) {
        return SafeArea(
          child: Wrap(
            children: [
              ListTile(
                leading:
                    const Icon(
                  Icons.photo_library,
                ),
                title:
                    const Text(
                  'Choose from Gallery',
                ),
                onTap: () {
                  Navigator.pop(
                    context,
                  );

                  pickProfileImage(
                    ImageSource
                        .gallery,
                  );
                },
              ),
              ListTile(
                leading:
                    const Icon(
                  Icons.camera_alt,
                ),
                title:
                    const Text(
                  'Take Photo',
                ),
                onTap: () {
                  Navigator.pop(
                    context,
                  );

                  pickProfileImage(
                    ImageSource
                        .camera,
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }

  // ==========================================================
  // DATE PICKER
  // ==========================================================

  Future<void> pickBirthday() async {
    DateTime initialDate =
        DateTime(2000, 1, 1);

    if (birthday.isNotEmpty) {
      try {
        final parsed =
            DateTime.tryParse(
          birthday,
        );

        if (parsed != null) {
          initialDate = parsed;
        }
      } catch (_) {}
    }

    final now = DateTime.now();

    if (initialDate.isAfter(now)) {
      initialDate = now;
    }

    final selected =
        await showDatePicker(
      context: context,
      initialDate: initialDate,
      firstDate:
          DateTime(1900),
      lastDate: now,
      helpText:
          'Select your birthday',
    );

    if (selected == null) {
      return;
    }

    if (!mounted) return;

    final month =
        selected.month
            .toString()
            .padLeft(2, '0');

    final day =
        selected.day
            .toString()
            .padLeft(2, '0');

    setState(() {
      birthday =
          '${selected.year}-$month-$day';
    });
  }

  String countryFlag(String value) {
    const flags = {
      'Pakistan': '🇵🇰',
      'India': '🇮🇳',
      'United Arab Emirates': '🇦🇪',
      'United Kingdom': '🇬🇧',
      'Saudi Arabia': '🇸🇦',
      'Bangladesh': '🇧🇩',
      'Nepal': '🇳🇵',
      'Qatar': '🇶🇦',
      'Kuwait': '🇰🇼',
      'Oman': '🇴🇲',
      'Bahrain': '🇧🇭',
      'United States': '🇺🇸',
      'Canada': '🇨🇦',
      'Australia': '🇦🇺',
      'Germany': '🇩🇪',
      'France': '🇫🇷',
      'Turkey': '🇹🇷',
    };
    return flags[value] ?? '🌍';
  }

  // ==========================================================
  // SAVE PROFILE
  // ==========================================================

  Future<void> saveProfile() async {
    final name =
        nameController.text.trim();

    final signature =
        signatureController.text.trim();

    if (name.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content:
              Text('Name is required'),
        ),
      );

      return;
    }

    if (country.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Please choose your country',
          ),
        ),
      );
      return;
    }

    if (gender.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Please choose your gender',
          ),
        ),
      );
      return;
    }

    if (name.length > 50) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Name must be 50 characters or less',
          ),
        ),
      );

      return;
    }

    if (signature.length > 150) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Signature must be 150 characters or less',
          ),
        ),
      );

      return;
    }

    setState(() {
      saving = true;
    });

    try {
      // ------------------------------------------------------
      // STEP 1: SAVE NAME / SIGNATURE / BIRTHDAY
      // ------------------------------------------------------

      await api.saveProfileDetails(
        widget.token,
        name,
        signature,
        birthday,
        country: country,
        gender: gender,
      );

      // ------------------------------------------------------
      // STEP 2: UPLOAD NEW DP IF SELECTED
      // ------------------------------------------------------

      if (selectedImage != null) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(
            const SnackBar(
              content: Text(
                'Uploading profile photo...',
              ),
            ),
          );
        }

        final avatarUrl =
            await uploadProfilePhotoToCloudinary(
          selectedImage!.path,
        );

        if (avatarUrl == null) {
          throw Exception(
            'Profile photo upload failed',
          );
        }

        await api.saveProfilePhoto(
          widget.token,
          avatarUrl,
        );
      }

      // ------------------------------------------------------
      // STEP 3: LOAD COMPLETE UPDATED USER
      // ------------------------------------------------------

      final result =
          await api.me(
        widget.token,
      );

      final updatedUser =
          result['user'];

      if (!mounted) return;

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        const SnackBar(
          content: Text(
            'Profile updated successfully',
          ),
        ),
      );

      final updatedUserMap =
          Map<String, dynamic>.from(
        updatedUser,
      );

      updatedUserMap['country'] = country;
      updatedUserMap['gender'] = gender;

      Navigator.pop(
        context,
        updatedUserMap,
      );
    } catch (e) {
      if (!mounted) return;

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(
        SnackBar(
          content: Text(
            e.toString().replaceFirst(
                  'Exception: ',
                  '',
                ),
          ),
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          saving = false;
        });
      }
    }
  }

  // ==========================================================
  // EDIT PROFILE UI
  // ==========================================================

  @override
  Widget build(
    BuildContext context,
  ) {
    ImageProvider<Object>?
        avatarImage;

    if (selectedImage != null) {
      avatarImage =
          FileImage(
        File(
          selectedImage!.path,
        ),
      );
    } else if (currentAvatarUrl
        .isNotEmpty) {
      avatarImage =
          NetworkImage(
        currentAvatarUrl,
      );
    }

    return Scaffold(
      appBar: AppBar(
        title:
            const Text(
          'Edit Profile',
        ),
      ),
      body: SafeArea(
        child:
            SingleChildScrollView(
          padding:
              const EdgeInsets.all(20),
          child: Column(
            children: [
              const SizedBox(
                height: 15,
              ),

              // ==================================================
              // PROFILE PHOTO
              // ==================================================

              GestureDetector(
                onTap:
                    saving
                        ? null
                        : showImageOptions,
                child: Stack(
                  children: [
                    CircleAvatar(
                      radius: 65,
                      backgroundImage:
                          avatarImage,
                      child: avatarImage ==
                              null
                          ? const Icon(
                              Icons.person,
                              size: 65,
                            )
                          : null,
                    ),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child:
                          Container(
                        padding:
                            const EdgeInsets
                                .all(10),
                        decoration:
                            const BoxDecoration(
                          color: Colors
                              .deepPurple,
                          shape:
                              BoxShape
                                  .circle,
                        ),
                        child:
                            const Icon(
                          Icons
                              .camera_alt,
                          color: Colors
                              .white,
                          size: 22,
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              const SizedBox(
                height: 10,
              ),

              const Text(
                'Tap photo to change',
                style: TextStyle(
                  color: Colors.grey,
                ),
              ),

              const SizedBox(
                height: 30,
              ),

              // ==================================================
              // NAME
              // ==================================================

              TextField(
                controller:
                    nameController,
                maxLength: 50,
                textCapitalization:
                    TextCapitalization
                        .words,
                decoration:
                    const InputDecoration(
                  labelText:
                      'Name',
                  hintText:
                      'Enter your name',
                  prefixIcon:
                      Icon(
                    Icons
                        .person_outline,
                  ),
                  border:
                      OutlineInputBorder(),
                ),
              ),

              const SizedBox(
                height: 10,
              ),

              // ==================================================
              // SIGNATURE
              // ==================================================

              TextField(
                controller:
                    signatureController,
                maxLength: 150,
                maxLines: 3,
                decoration:
                    const InputDecoration(
                  labelText:
                      'Signature',
                  hintText:
                      'Write something about yourself',
                  prefixIcon:
                      Icon(
                    Icons
                        .edit_note,
                  ),
                  border:
                      OutlineInputBorder(),
                ),
              ),

              const SizedBox(
                height: 10,
              ),

              // ==================================================
              // COUNTRY
              // ==================================================

              DropdownButtonFormField<String>(
                value: countries.contains(country)
                    ? country
                    : null,
                decoration:
                    const InputDecoration(
                  labelText: 'Country',
                  prefixIcon:
                      Icon(Icons.public),
                  border:
                      OutlineInputBorder(),
                ),
                items: countries.map(
                  (item) {
                    return DropdownMenuItem<String>(
                      value: item,
                      child: Text(
                        '${countryFlag(item)}  $item',
                      ),
                    );
                  },
                ).toList(),
                onChanged: saving
                    ? null
                    : (value) {
                        if (value == null) return;
                        setState(() {
                          country = value;
                        });
                      },
              ),

              const SizedBox(
                height: 15,
              ),

              // ==================================================
              // GENDER
              // ==================================================

              DropdownButtonFormField<String>(
                value: genders.contains(gender)
                    ? gender
                    : null,
                decoration:
                    InputDecoration(
                  labelText: 'Gender',
prefixIcon: Container(
  margin: const EdgeInsets.all(10),
  width: 28,
  height: 28,
  decoration: BoxDecoration(
    color: gender == 'Male'
        ? Colors.blue
        : Colors.pink,
    borderRadius: BorderRadius.circular(5),
  ),
  child: Icon(
    gender == 'Male'
        ? Icons.male
        : Icons.female,
    color: Colors.white,
    size: 20,
  ),
),
                  border:
                      OutlineInputBorder(),
                ),
                items: genders.map(
                  (item) {
                    return DropdownMenuItem<String>(
                      value: item,
                      child: Text(item),
                    );
                  },
                ).toList(),
                onChanged: saving
                    ? null
                    : (value) {
                        if (value == null) return;
                        setState(() {
                          gender = value;
                        });
                      },
              ),

              const SizedBox(
                height: 15,
              ),

              // ==================================================
              // BIRTHDAY
              // ==================================================

              InkWell(
                onTap:
                    saving
                        ? null
                        : pickBirthday,
                borderRadius:
                    BorderRadius
                        .circular(12),
                child:
                    InputDecorator(
                  decoration:
                      const InputDecoration(
                    labelText:
                        'Birthday',
                    prefixIcon:
                        Icon(
                      Icons
                          .cake_outlined,
                    ),
                    suffixIcon:
                        Icon(
                      Icons
                          .calendar_month,
                    ),
                    border:
                        OutlineInputBorder(),
                  ),
                  child: Text(
                    birthday.isEmpty
                        ? 'Select birthday'
                        : birthday,
                    style:
                        TextStyle(
                      color:
                          birthday.isEmpty
                              ? Colors
                                  .grey
                              : Colors
                                  .black87,
                    ),
                  ),
                ),
              ),

              const SizedBox(
                height: 30,
              ),

              // ==================================================
              // SAVE BUTTON
              // ==================================================

              SizedBox(
                width:
                    double.infinity,
                height: 52,
                child:
                    ElevatedButton.icon(
                  onPressed:
                      saving
                          ? null
                          : saveProfile,
                  icon: saving
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child:
                              CircularProgressIndicator(
                            strokeWidth:
                                2,
                            color: Colors
                                .white,
                          ),
                        )
                      : const Icon(
                          Icons.save,
                        ),
                  label: Text(
                    saving
                        ? 'Saving...'
                        : 'Save Profile',
                  ),
                ),
              ),

              const SizedBox(
                height: 20,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class RoomSettingsScreen extends StatefulWidget {
  final String roomName;
  final int seatCount;
  final String greeting;
  final String roomPassword;

  const RoomSettingsScreen({
    super.key,
    required this.roomName,
    required this.seatCount,
    required this.greeting,
    required this.roomPassword,
  });

  @override
  State<RoomSettingsScreen> createState() =>
      _RoomSettingsScreenState();
}

class _RoomSettingsScreenState
    extends State<RoomSettingsScreen> {
  late TextEditingController nameController;
  late TextEditingController greetingController;
  late TextEditingController passwordController;

  late int selectedSeats;
  bool passwordEnabled = false;
   
    final ImagePicker _roomImagePicker = ImagePicker();
XFile? _selectedRoomImage;

  void _roomMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  void initState() {
    super.initState();
    nameController =
        TextEditingController(text: widget.roomName);
    greetingController =
        TextEditingController(text: widget.greeting);
    passwordController =
        TextEditingController(text: widget.roomPassword);
    selectedSeats = widget.seatCount;
    passwordEnabled = widget.roomPassword.isNotEmpty;
  }

  @override
  void dispose() {
    nameController.dispose();
    greetingController.dispose();
    passwordController.dispose();
    super.dispose();
  }

  void editText({
    required String title,
    required TextEditingController controller,
    int maxLength = 100,
  }) {
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: const Color(0xFF382D30),
        title: Text(
          title,
          style: const TextStyle(color: Colors.white),
        ),
        content: TextField(
          controller: controller,
          maxLength: maxLength,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            enabledBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: Colors.pink),
            ),
            focusedBorder: UnderlineInputBorder(
              borderSide: BorderSide(color: Colors.pink),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.pop(dialogContext);
              setState(() {});
            },
            child: const Text('Save'),
          ),
        ],
      ),
    );
  }

  Widget settingRow({
    required IconData icon,
    required String title,
    required String value,
    required VoidCallback onTap,
  }) {
    return ListTile(
      leading: Icon(icon, color: Colors.pinkAccent),
      title: Text(
        title,
        style: const TextStyle(color: Colors.white),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Flexible(
            child: Text(
              value,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white70),
            ),
          ),
          const SizedBox(width: 8),
          const Icon(Icons.arrow_forward_ios,
              color: Colors.white70, size: 16),
        ],
      ),
      onTap: onTap,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        leading: IconButton(
          icon: const Icon(
            Icons.arrow_back_ios,
            color: Colors.pinkAccent,
          ),
          onPressed: () => Navigator.pop(context),
        ),
        title: const Text(
          'Room Settings',
          style: TextStyle(
            color: Colors.white,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Container(
            decoration: BoxDecoration(
              color: const Color(0xFF382D30),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              children: [
                settingRow(
                  icon: Icons.image_outlined,
                  title: 'Room Picture',
                  value: 'Change',
                  onTap: () {
                    showModalBottomSheet(
                      context: context,
                      backgroundColor:
                          const Color(0xFF382D30),
                      builder: (sheetContext) =>
                          SafeArea(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ListTile(
                              leading: const Icon(
                                Icons.camera_alt,
                                color: Colors.white,
                              ),
                              title: const Text(
                                'Camera',
                                style: TextStyle(
                                    color: Colors.white),
                              ),
                                
onTap: () async {
  Navigator.pop(sheetContext);
  final cameraStatus = await Permission.camera.request();
  if (!cameraStatus.isGranted) {
    _roomMessage(
      cameraStatus.isPermanentlyDenied
          ? 'Camera permission is disabled. Enable it in app settings to take a room photo.'
          : 'Allow camera permission to take a room photo.',
    );
    if (cameraStatus.isPermanentlyDenied) {
      await openAppSettings();
    }
    return;
  }

  final XFile? image = await _roomImagePicker.pickImage(
    source: ImageSource.camera,
    imageQuality: 80,
    maxWidth: 800,
    maxHeight: 800,
  );

  if (image != null && mounted) {
    final croppedImage = await _cropMindoDpSquare(context, image);
    if (croppedImage == null || !mounted) return;
    setState(() {
      _selectedRoomImage = croppedImage;
    });
  }
},
                            ),
                            ListTile(
                              leading: const Icon(
                                Icons.photo_library,
                                color: Colors.white,
                              ),
                              title: const Text(
                                'Gallery',
                                style: TextStyle(
                                    color: Colors.white),
                              ),
onTap: () async {
Navigator.pop(sheetContext);

final XFile? image = await _roomImagePicker.pickImage(
source: ImageSource.gallery,
imageQuality: 80,
maxWidth: 800,
maxHeight: 800,
);

if (image != null && mounted) {
final croppedImage = await _cropMindoDpSquare(context, image);
if (croppedImage == null || !mounted) return;
setState(() {
_selectedRoomImage = croppedImage;
});
}
},

                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const Divider(color: Colors.white12, height: 1),
                settingRow(
                  icon: Icons.edit,
                  title: 'Room Name',
                  value: nameController.text,
                  onTap: () => editText(
                    title: 'Room Name',
                    controller: nameController,
                    maxLength: 30,
                  ),
                ),
                const Divider(color: Colors.white12, height: 1),
                settingRow(
                  icon: Icons.lock_outline,
                  title: 'Room Password',
                  value: passwordEnabled ? 'Locked' : 'Unlocked',
                  onTap: () {
                    showDialog(
                      context: context,
                      builder: (dialogContext) =>
                          StatefulBuilder(
                        builder: (context, updateDialog) =>
                            AlertDialog(
                          backgroundColor:
                              const Color(0xFF382D30),
                          title: const Text(
                            'Room Password',
                            style: TextStyle(color: Colors.white),
                          ),
                          content: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SwitchListTile(
                                contentPadding: EdgeInsets.zero,
                                title: const Text(
                                  'Enable room lock',
                                  style: TextStyle(
                                      color: Colors.white),
                                ),
                                value: passwordEnabled,
                                activeThumbColor:
                                    Colors.pinkAccent,
                                onChanged: (value) {
                                  updateDialog(() {
                                    passwordEnabled = value;
                                  });
                                  setState(() {});
                                },
                              ),
                              if (passwordEnabled)
                                TextField(
                                  controller: passwordController,
                                  obscureText: true,
                                  style: const TextStyle(
                                      color: Colors.white),
                                  decoration: const InputDecoration(
                                    hintText: 'Enter password',
                                    hintStyle: TextStyle(
                                        color: Colors.white54),
                                  ),
                                ),
                            ],
                          ),
                          actions: [
                            TextButton(
                              onPressed: () =>
                                  Navigator.pop(dialogContext),
                              child: const Text('Save'),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
                const Divider(color: Colors.white12, height: 1),
                settingRow(
                  icon: Icons.event_seat_outlined,
                  title: 'Seat Layout',
                  value: '$selectedSeats Seats',
                  onTap: () {
                    showModalBottomSheet(
                      context: context,
                      backgroundColor:
                          const Color(0xFF382D30),
                      builder: (sheetContext) => SafeArea(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [5, 10, 15, 20, 25]
                              .map((count) => ListTile(
                                    title: Text(
                                      '$count Seats',
                                      style: const TextStyle(
                                          color: Colors.white),
                                    ),
                                    trailing:
                                        selectedSeats == count
                                            ? const Icon(
                                                Icons.check,
                                                color: Colors.pinkAccent,
                                              )
                                            : null,
                                    onTap: () {
                                      setState(() {
                                        selectedSeats = count;
                                      });
                                      Navigator.pop(sheetContext);
                                    },
                                  ))
                              .toList(),
                        ),
                      ),
                    );
                  },
                ),
                const Divider(color: Colors.white12, height: 1),
              ],
            ),
          ),
          const SizedBox(height: 24),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: Colors.pinkAccent,
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(vertical: 15),
            ),
            onPressed: () {
              Navigator.pop(context, {
                'roomName': nameController.text.trim(),
                'seatCount': selectedSeats,
                'roomPassword': passwordEnabled
                    ? passwordController.text
                    : '',
              });
            },
            child: const Text(
              'Save Settings',
              style: TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// VOICE ROOM UI
// ============================================================

class RoomGiftAnimation extends StatefulWidget {
  final Map<String, dynamic> event;
  const RoomGiftAnimation({super.key, required this.event});
  @override
  State<RoomGiftAnimation> createState() => _RoomGiftAnimationState();
}

class _RoomGiftAnimationState extends State<RoomGiftAnimation> {
  VideoPlayerController? _video;
  bool _failed = false;
  @override
  void initState() { super.initState(); _initVideo(); }
  Future<void> _initVideo() async {
    final url='${widget.event['mp4_url'] ?? ''}'.trim();
    if (!url.startsWith('https://')) return;
    final c=VideoPlayerController.networkUrl(Uri.parse(url)); _video=c;
    try {
      await c.initialize();
      if (!mounted) return;
      final duration=c.value.duration;
      final speed=duration.inMilliseconds>15000 ? duration.inMilliseconds/15000.0 : 1.0;
      await c.setPlaybackSpeed(speed);
      await c.setLooping(false); await c.setVolume(0); await c.play();
      if (mounted) setState(() {});
    } catch (_) { if (mounted) setState(()=>_failed=true); }
  }
  @override
  void dispose(){_video?.dispose();super.dispose();}
  @override
  Widget build(BuildContext context){
    final mp4='${widget.event['mp4_url'] ?? ''}'.trim();
    final gif='${widget.event['gif_url'] ?? ''}'.trim();
    final svga='${widget.event['svga_url'] ?? ''}'.trim();
    final image='${widget.event['gift_image'] ?? ''}'.trim();
    if(mp4.startsWith('https://')){
      final c=_video;
      if(c!=null && c.value.isInitialized && !_failed) return FittedBox(fit:BoxFit.contain,child:SizedBox(width:c.value.size.width,height:c.value.size.height,child:VideoPlayer(c)));
      if(!_failed)return const Center(child:CircularProgressIndicator(strokeWidth:2,color:Color(0xFFFFD36A)));
    }
    if(gif.startsWith('https://')) return Image.network(gif,width:88,height:88,fit:BoxFit.contain,errorBuilder:(_,__,___)=>const Icon(Icons.card_giftcard,color:Color(0xFFFFD36A),size:38));
    if(svga.startsWith('https://')) return SVGAEasyPlayer(resUrl:svga,loops:0,isMute:true,fit:BoxFit.contain);
    if(image.startsWith('https://')) return Image.network(image,width:88,height:88,fit:BoxFit.contain,errorBuilder:(_,__,___)=>const Icon(Icons.card_giftcard,color:Color(0xFFFFD36A),size:38));
    return const Icon(Icons.card_giftcard,color:Color(0xFFFFD36A),size:38);
  }
}



class _MindoRoomChatWordLimitFormatter extends TextInputFormatter {
  final int maxWords;
  const _MindoRoomChatWordLimitFormatter(this.maxWords);

  int _wordCount(String value) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return 0;
    return trimmed.split(RegExp(r'\s+')).length;
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (_wordCount(newValue.text) <= maxWords) return newValue;
    return oldValue;
  }
}

class RoomChatSheet extends StatefulWidget {
  final String token;
  final String roomId;
  final String selectedFeed;
  final List<Map<String, dynamic>> giftEvents;
  final List<Map<String, dynamic>> entryEvents;
  final String systemNotice;
  final VoidCallback? onMessageSent;
  final bool showComposer;
  final bool emojiMode;
  final VoidCallback onToggleEmoji;
  final VoidCallback? onTapOutside;
  final ValueChanged<Map<String, dynamic>>? onOpenMiniProfile;
  const RoomChatSheet({super.key, required this.token, required this.roomId, required this.selectedFeed, required this.giftEvents, required this.entryEvents, required this.systemNotice, required this.showComposer, required this.emojiMode, required this.onToggleEmoji, this.onMessageSent, this.onTapOutside, this.onOpenMiniProfile});
  @override
  State<RoomChatSheet> createState() => _RoomChatSheetState();
}

class _RoomChatSheetState extends State<RoomChatSheet> {
  final TextEditingController _controller = TextEditingController();
  final FocusNode _inputFocus = FocusNode();
  final ScrollController _scroll = ScrollController();
  final List<Map<String, dynamic>> _messages = [];
  // Remember entry banners that have already played their entrance animation.
  // ListView may dispose/rebuild off-screen rows while scrolling; those rows
  // must return directly to their resting position instead of animating again.
  final Set<String> _roomEntryAnimationsPlayed = <String>{};
  Timer? _poll;
  Timer? _bubbleRefresh;
  String _activeChatBubbleKey = 'mindo_default';
  bool _loading = true;
  final List<Map<String, dynamic>> _pendingMessages = [];
  String? _error;

  @override
  void initState() {
    super.initState();
    _load(initial: true);
    _loadChatBubbleEntitlement();
    _loadKeyboardTheme();
    _poll = Timer.periodic(const Duration(seconds: 2), (_) => _load());
    // Re-check periodically so an expired VIP/purchased bubble falls back to
    // the permanent default even while the user remains inside a room.
    _bubbleRefresh = Timer.periodic(const Duration(seconds: 45), (_) => _loadChatBubbleEntitlement());
  }

  Future<void> _loadChatBubbleEntitlement() async {
    try {
      final result = await api.getMyChatBubble(widget.token);
      final bubble = result['bubble'];
      final key = bubble is Map ? (bubble['bubble_key']?.toString() ?? 'mindo_default') : 'mindo_default';
      if (mounted && key != _activeChatBubbleKey) setState(() => _activeChatBubbleKey = key);
    } catch (e) {
      // Keep the permanent default style if the entitlement service is
      // temporarily unavailable; never block room chat rendering.
      debugPrint('Chat bubble entitlement refresh failed: $e');
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _bubbleRefresh?.cancel();
    _controller.dispose();
    _inputFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load({bool initial = false}) async {
    if (!mounted) return;
    try {
      final result = await api.getRoomChatMessages(widget.token, widget.roomId);
      final rows = (result['messages'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e)).toList();
      if (!mounted) return;
      // Keep optimistic local sends visible until the server confirms them.
      final visibleRows = <Map<String, dynamic>>[...rows, ..._pendingMessages];
      final changed = visibleRows.length != _messages.length ||
          (visibleRows.isNotEmpty && _messages.isNotEmpty &&
           visibleRows.last['id']?.toString() != _messages.last['id']?.toString());
      // Avoid rebuilding the entire custom keyboard on every unchanged poll.
      if (changed || initial || _loading || _error != null) {
        setState(() {
          _messages..clear()..addAll(visibleRows);
          _loading = false;
          _error = null;
        });
      }
      if (changed || initial) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scroll.hasClients) {
            _scroll.jumpTo(_scroll.position.maxScrollExtent);
          }
        });
      }
    } catch (e) {
      if (mounted) setState(() {
        _loading = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _send() async {
    final body = _controller.text.trim();
    if (body.isEmpty) return;

    // Clear the composer and show the message immediately. Network latency must
    // not make the keyboard or send button feel stuck.
    final localId = 'local-${DateTime.now().microsecondsSinceEpoch}';
    final optimistic = <String, dynamic>{
      'id': localId,
      'body': body,
      'sender_name': 'Me',
      'sender_avatar': '',
      'is_me': true,
      '_pending': true,
    };
    _controller.clear();
    _pendingMessages.add(optimistic);
    if (mounted) {
      setState(() => _messages.add(optimistic));
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
      });
    }

    try {
      await api.sendRoomChatMessage(widget.token, widget.roomId, body);
      _pendingMessages.removeWhere((m) => m['id'] == localId);
      await _load();
      if (mounted) widget.onMessageSent?.call();
    } catch (e) {
      _pendingMessages.removeWhere((m) => m['id'] == localId);
      if (mounted) {
        setState(() => _messages.removeWhere((m) => m['id'] == localId));
        // Restore the text only if the user has not started composing another
        // message while this request was in flight.
        if (_controller.text.isEmpty) _controller.text = body;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(e.toString().replaceFirst('Exception: ', '')),
          backgroundColor: const Color(0xFF8F173C),
        ));
      }
    }
  }

  static const Color _mindoKeyboardBg = Color(0xFF10051F);
  static const Color _mindoKeyboardKey = Color(0xFF180B2C);
  static const Color _mindoKeyboardGold = Color(0xFFFFD400);
  bool _symbols = false;
  bool _shift = true;
  String _keyboardLanguage = 'English';
  // 0 = Neon Purple, 1 = Royal Black/Gold, 2 = Royal Sapphire/Gold.
  int _keyboardThemeIndex = 0;
  bool get _royalKeyboardTheme => _keyboardThemeIndex == 1;
  bool get _sapphireKeyboardTheme => _keyboardThemeIndex == 2;

  Future<void> _loadKeyboardTheme() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final savedIndex = prefs.getInt('mindo_room_keyboard_theme_index')
          ?? ((prefs.getBool('mindo_room_keyboard_royal_theme') ?? false) ? 1 : 0);
      final safeIndex = savedIndex.clamp(0, 2);
      if (mounted && safeIndex != _keyboardThemeIndex) {
        setState(() => _keyboardThemeIndex = safeIndex);
      }
    } catch (e) { debugPrint('MINDO keyboard theme load failed: $e'); }
  }

  Future<void> _toggleKeyboardTheme() async {
    final next = (_keyboardThemeIndex + 1) % 3;
    setState(() => _keyboardThemeIndex = next);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('mindo_room_keyboard_theme_index', next);
      await prefs.setBool('mindo_room_keyboard_royal_theme', next == 1);
    } catch (e) { debugPrint('MINDO keyboard theme save failed: $e'); }
  }

  void _cycleKeyboardLanguage() {
    setState(() {
      _keyboardLanguage = _keyboardLanguage == 'English'
          ? 'Urdu'
          : _keyboardLanguage == 'Urdu'
              ? 'Arabic'
              : 'English';
      _symbols = false;
      _shift = _keyboardLanguage == 'English';
    });
  }

  TextDirection get _keyboardTextDirection =>
      _keyboardLanguage == 'English' ? TextDirection.ltr : TextDirection.rtl;

  static const List<String> _emojiItems = [
    '😀','😃','😄','😁','😆','😅','😂','🤣','😊','😇','🙂','🙃',
    '😉','😍','🥰','😘','😗','😋','😎','🤩','🥳','😭','😢','😡',
    '🤔','🤗','🤝','👏','👍','👎','🙏','❤️','💖','💕','🔥','🎉',
    '🎁','🎤','🎧','👑','💎','🌹','✨','💯','🙌','💃','🕺','🤍',
  ];

  void _insertCustomText(String value) {
    final old = _controller.value;
    final start = old.selection.isValid ? old.selection.start : old.text.length;
    final end = old.selection.isValid ? old.selection.end : old.text.length;
    final candidate = old.text.replaceRange(start, end, value);
    final trimmed = candidate.trim();
    final count = trimmed.isEmpty ? 0 : trimmed.split(RegExp(r'\s+')).length;
    if (count > 160) return;
    _controller.value = TextEditingValue(
      text: candidate,
      selection: TextSelection.collapsed(offset: start + value.length),
    );
  }

  void _deleteCustomText() {
    final old = _controller.value;
    final start = old.selection.isValid ? old.selection.start : old.text.length;
    final end = old.selection.isValid ? old.selection.end : old.text.length;
    if (start == 0 && start == end) return;
    final from = start == end ? start - 1 : start;
    _controller.value = TextEditingValue(
      text: old.text.replaceRange(from, end, ''),
      selection: TextSelection.collapsed(offset: from),
    );
  }

  Widget _mindoKey(
    String label, {
    VoidCallback? onTap,
    int flex = 1,
    bool special = false,
    IconData? icon,
    bool brand = false,
  }) {
    return Expanded(
      flex: flex,
      child: RepaintBoundary(
        child: Padding(
        padding: const EdgeInsets.all(2.5),
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(13),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: _royalKeyboardTheme
                  ? const [Color(0xFFFFE7A0), Color(0xFFC88924), Color(0xFFFFD76A)]
                  : _sapphireKeyboardTheme
                      ? const [Color(0xFFFFE6A0), Color(0xFFB87922), Color(0xFFFFD45C), Color(0xFF39BFFF)]
                      : const [Color(0xFFFF36D2), Color(0xFF4B7BFF), Color(0xFF00F0A8), Color(0xFFFFD43B)],
            ),
            boxShadow: _royalKeyboardTheme || _sapphireKeyboardTheme
                ? [BoxShadow(color: (_sapphireKeyboardTheme ? const Color(0xFF19AFFF) : const Color(0xFFFFC34D)).withOpacity(.24), blurRadius: 8, spreadRadius: .4)]
                : [
                    BoxShadow(color: const Color(0xFFFF22D3).withOpacity(.20), blurRadius: 8, spreadRadius: .4),
                    BoxShadow(color: const Color(0xFF00C8FF).withOpacity(.12), blurRadius: 12, spreadRadius: .5),
                  ],
          ),
          padding: const EdgeInsets.all(2),
          child: Material(
            color: Colors.transparent,
            borderRadius: BorderRadius.circular(11),
            child: Ink(
              decoration: BoxDecoration(
                color: _royalKeyboardTheme ? const Color(0xFF100817) : _sapphireKeyboardTheme ? const Color(0xFF06152F) : (brand ? const Color(0xFF210B36) : _mindoKeyboardKey),
                borderRadius: BorderRadius.circular(11),
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: _royalKeyboardTheme
                      ? (brand ? const [Color(0xFF321B31), Color(0xFF100817)] : const [Color(0xFF24162A), Color(0xFF0B0710)])
                      : _sapphireKeyboardTheme
                          ? (brand ? const [Color(0xFF123E78), Color(0xFF06152F)] : const [Color(0xFF123D70), Color(0xFF06152D)])
                          : (brand ? const [Color(0xFF2C0A3F), Color(0xFF120923)] : const [Color(0xFF21102F), Color(0xFF10091D)]),
                ),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(11),
                onTap: onTap,
                splashFactory: NoSplash.splashFactory,
                highlightColor: Colors.transparent,
                enableFeedback: false,
                child: SizedBox(
                  height: 45,
                  child: Center(
                    child: icon != null
                        ? Icon(
                            icon,
                            color: (special || _royalKeyboardTheme || _sapphireKeyboardTheme) ? const Color(0xFFFFD15A) : Colors.white,
                            size: 25,
                          )
                        : Text(
                            label,
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.clip,
                            style: TextStyle(
                              color: brand ? Colors.white : Colors.white,
                              fontSize: brand ? 17 : 18,
                              fontWeight: FontWeight.w700,
                              letterSpacing: brand ? .7 : 0,
                              shadows: _royalKeyboardTheme ? const [Shadow(color: Color(0xFFFFC34D), blurRadius: 3)] : _sapphireKeyboardTheme ? const [Shadow(color: Color(0xFF168DFF), blurRadius: 4)] : const [Shadow(color: Color(0xFFFF28D7), blurRadius: 5)],
                            ),
                          ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
      ),
    );
  }

  Widget _mindoKeyboard() {
    final top = _symbols
        ? '1234567890'
        : _keyboardLanguage == 'Urdu'
            ? 'قوعرتےئیہپ'
            : _keyboardLanguage == 'Arabic'
                ? 'ضصثقفغعهخح'
                : 'qwertyuiop';
    final middle = _symbols
        ? '@#\$%&-+()'
        : _keyboardLanguage == 'Urdu'
            ? 'اسدفگحجل'
            : _keyboardLanguage == 'Arabic'
                ? 'شسيبلاتنمك'
                : 'asdfghjkl';
    final bottom = _symbols
        ? '*\"\':;!/?'
        : _keyboardLanguage == 'Urdu'
            ? 'زخچطبنم'
            : _keyboardLanguage == 'Arabic'
                ? 'ئءؤرلاىةوز'
                : 'zxcvbnm';
    if (widget.emojiMode) {
      return Container(
        height: 224,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: _royalKeyboardTheme ? const [Color(0xFF170D1D), Color(0xFF08060B), Color(0xFF241528)] : _sapphireKeyboardTheme ? const [Color(0xFF08264C), Color(0xFF030B1C), Color(0xFF0B3260)] : const [Color(0xFF160625), Color(0xFF090D2A), Color(0xFF21072E)],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(8, 7, 8, 9),
        child: Column(children: [
          Row(children: [
            const Expanded(
              child: Text(
                'MINDO EMOJI',
                style: TextStyle(
                  color: Color(0xFFFFE34D),
                  fontWeight: FontWeight.w900,
                  letterSpacing: 1.2,
                ),
              ),
            ),
            IconButton(
              onPressed: widget.onToggleEmoji,
              icon: const Icon(Icons.keyboard_alt_rounded, color: Color(0xFFFFE34D)),
            ),
          ]),
          Expanded(
            child: GridView.builder(
              padding: EdgeInsets.zero,
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 8,
                mainAxisSpacing: 3,
                crossAxisSpacing: 3,
              ),
              itemCount: _emojiItems.length,
              itemBuilder: (_, i) => InkWell(
                onTap: () => _insertCustomText(_emojiItems[i]),
                child: Center(
                  child: Text(_emojiItems[i], style: const TextStyle(fontSize: 23)),
                ),
              ),
            ),
          ),
        ]),
      );
    }

    return Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: _royalKeyboardTheme
              ? const [Color(0xFF1C1020), Color(0xFF09070D), Color(0xFF211326), Color(0xFF08060B)]
              : _sapphireKeyboardTheme
                  ? const [Color(0xFF08264C), Color(0xFF030B1C), Color(0xFF0B3260), Color(0xFF041126)]
                  : const [Color(0xFF21051F), Color(0xFF10072C), Color(0xFF071A3B), Color(0xFF18052A)],
        ),
      ),
      padding: const EdgeInsets.fromLTRB(5, 7, 5, 8),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        Directionality(
          textDirection: _keyboardTextDirection,
          child: Row(
          children: top.split('').map((c) {
            final value = _shift && !_symbols ? c.toUpperCase() : c;
            return _mindoKey(value, onTap: () => _insertCustomText(value));
          }).toList(),
        )),
        Directionality(
          textDirection: _keyboardTextDirection,
          child: Row(
          children: middle.split('').map((c) {
            final value = _shift && !_symbols ? c.toUpperCase() : c;
            return _mindoKey(value, onTap: () => _insertCustomText(value));
          }).toList(),
        )),
        Directionality(
          textDirection: _keyboardTextDirection,
          child: Row(children: [
          _mindoKey(
            '',
            flex: 14,
            special: true,
            icon: Icons.arrow_upward_rounded,
            onTap: () => setState(() => _shift = !_shift),
          ),
          ...bottom.split('').map((c) {
            final value = _shift && !_symbols ? c.toUpperCase() : c;
            return _mindoKey(value, flex: 9, onTap: () => _insertCustomText(value));
          }),
          _mindoKey(
            '',
            flex: 14,
            special: true,
            icon: Icons.backspace_rounded,
            onTap: _deleteCustomText,
          ),
        ])),
        Row(children: [
          _mindoKey(
            _symbols ? 'ABC' : '?123',
            flex: 16,
            special: true,
            onTap: () => setState(() => _symbols = !_symbols),
          ),
          _mindoKey(
            _keyboardLanguage == 'English' ? 'EN' : _keyboardLanguage == 'Urdu' ? 'اردو' : 'عربي',
            flex: 12,
            special: true,
            onTap: _cycleKeyboardLanguage,
          ),
          _mindoKey(',', flex: 7, onTap: () => _insertCustomText(',')),
          _mindoKey(
            '',
            flex: 10,
            special: true,
            icon: Icons.emoji_emotions_rounded,
            onTap: widget.onToggleEmoji,
          ),
          _mindoKey(
            'MINDO',
            flex: 30,
            brand: true,
            onTap: () => _insertCustomText(' '),
          ),
          _mindoKey(
            '',
            flex: 14,
            special: true,
            icon: Icons.brush_rounded,
            onTap: _toggleKeyboardTheme,
          ),
          _mindoKey('.', flex: 8, onTap: () => _insertCustomText('.')),
          _mindoKey(
            '',
            flex: 16,
            special: true,
            icon: Icons.keyboard_return_rounded,
            onTap: () => _insertCustomText(' '),
          ),
        ]),
      ]),
    );
  }

  Widget _level(String label, String? iconUrl, Color color) {
    final valid = iconUrl != null && iconUrl.startsWith('http');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      decoration: BoxDecoration(
        color: color.withOpacity(.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withOpacity(.75), width: .8),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (valid)
          Image.network(iconUrl!, width: 14, height: 14, fit: BoxFit.contain,
            errorBuilder: (_, __, ___) => Icon(Icons.shield_rounded, size: 13, color: color))
        else
          Icon(Icons.shield_rounded, size: 13, color: color),
        const SizedBox(width: 3),
        Text(label, style: TextStyle(color: color, fontSize: 9, fontWeight: FontWeight.w900)),
      ]),
    );
  }

  Widget _row(Map<String, dynamic> m) {
    if (m['is_system_notice'] == true) {
      return Align(
        alignment: Alignment.centerLeft,
        child: FractionallySizedBox(
          widthFactor: 0.70,
          child: Container(
            margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: const LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [Color(0xFF202C79), Color(0xFF8A176D), Color(0xFFFF6A19)],
              ),
              border: Border.all(color: const Color(0xFFFF8BCB), width: 1.5),
              boxShadow: [BoxShadow(color: Color(0x3BFF3DBB), blurRadius: 10)],
            ),
            child: Text(
              (m['body'] ?? '').toString(),
              style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.w800),
            ),
          ),
        ),
      );
    }
    final avatar = (m['sender_avatar'] ?? '').toString();
    final name = m['is_me'] == true
        ? 'Me'
        : (m['sender_name'] ?? 'MINDO User').toString();

    if (m['is_room_entry'] == true) {
      final avatarUrl = avatar.trim();
      final entryAnimationId = (m['id'] ?? 'room-entry').toString();
      // Play the slide-in only on the first render of this event. ListView
      // can recycle an off-screen row during scrolling; the same event must
      // not replay its entrance effect when it becomes visible again.
      final playEntryAnimation = _roomEntryAnimationsPlayed.add(entryAnimationId);
      return TweenAnimationBuilder<double>(
        key: ValueKey(entryAnimationId),
        tween: Tween<double>(begin: playEntryAnimation ? 1 : 0, end: 0),
        duration: playEntryAnimation
            ? const Duration(milliseconds: 720)
            : Duration.zero,
        curve: Curves.easeOutCubic,
        builder: (context, progress, child) => Transform.translate(
          offset: Offset(MediaQuery.of(context).size.width * progress, 0),
          child: child,
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: FractionallySizedBox(
            widthFactor: 0.70,
            child: Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(8, 4, 8, 4),
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(22),
              gradient: const LinearGradient(
                colors: [Color(0xFFFFC84A), Color(0xFF9D4BFF), Color(0xFF28C8FF), Color(0xFFFFC84A)],
              ),
              boxShadow: const [
                BoxShadow(color: Color(0x887B35FF), blurRadius: 12, spreadRadius: 1),
                BoxShadow(color: Color(0x66FFC94F), blurRadius: 7),
              ],
            ),
            child: Container(
              constraints: const BoxConstraints(minHeight: 0),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(20),
                gradient: const LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: [Color(0xFF4B087C), Color(0xFF86118C), Color(0xFF102B91)],
                ),
                border: Border.all(color: const Color(0xFFFFD36A), width: 1),
              ),
              child: Row(
                children: [
                  Container(
                    width: 34,
                    height: 34,
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(
                        colors: [Color(0xFFFFF0A0), Color(0xFFFF9D00), Color(0xFFFFE16A)],
                      ),
                      boxShadow: const [BoxShadow(color: Color(0xFFFFB52E), blurRadius: 8)],
                    ),
                    child: ClipOval(
                      child: Material(color: Colors.transparent, child: InkWell(
                        onTap: () => widget.onOpenMiniProfile?.call({
                          'id': m['user_id'] ?? m['sender_id'] ?? m['id'],
                          'public_uid': m['public_uid'],
                          'display_name': m['sender_name'] ?? name,
                          'username': m['sender_name'] ?? name,
                          'avatar_url': avatarUrl,
                          'room_role': m['room_role'] ?? 'member',
                        }),
                        child: avatarUrl.isNotEmpty
                            ? Image.network(avatarUrl, fit: BoxFit.cover,
                                errorBuilder: (_, __, ___) => const ColoredBox(color: Color(0xFF17172A), child: Icon(Icons.person, color: Colors.white70, size: 20)))
                            : const ColoredBox(color: Color(0xFF17172A), child: Icon(Icons.person, color: Colors.white70, size: 20)),
                      )),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _MindoRoleMarqueeName(
                          name: name,
                          isOwner: (m['room_role'] ?? m['role'])?.toString().toLowerCase() == 'owner',
                          isAdmin: ['admin', 'moderator'].contains((m['room_role'] ?? m['role'])?.toString().toLowerCase()),
                          fontSize: 13,
                          height: 18,
                        ),
                        const SizedBox(height: 1),
                        const Text(
                          "Enter the room let's make a fun",
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            height: 1.1,
                            shadows: [Shadow(color: Colors.black54, blurRadius: 3)],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          ),
        ),
      );
    }

    // Gift history follows the supplied room reference: rainbow sender and
    // receiver names on the first line, gift title on the second line, and
    // a static 40x40 gift image at the far right. Live gift animation remains
    // handled separately by RoomGiftAnimation.
    if (m['is_gift'] == true) {
      final receiver = (m['receiver_name'] ?? '').toString();
      final giftName = (m['gift_name'] ?? 'Gift').toString();
      final quantity = (m['quantity'] ?? 1).toString();
      final quantityValue = int.tryParse(quantity) ?? 1;
      final quantityText = quantityValue > 1 ? ' ×$quantityValue' : ' ×1';
      final giftImage = (m['gift_image'] ?? '').toString().trim();
      final fallbackEmoji = (m['gift_emoji'] ?? '🎁').toString();
      const historyFontSize = 16.0;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 3),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 5,
              runSpacing: 2,
              children: [
                AnimatedRainbowText(text: name, fontSize: historyFontSize,
                  fontWeight: FontWeight.w900, boxHeight: 22),
                const Text('send', style: TextStyle(color: Color(0xFF35DDEB),
                  fontSize: historyFontSize, fontWeight: FontWeight.w700)),
                AnimatedRainbowText(text: receiver, fontSize: historyFontSize,
                  fontWeight: FontWeight.w900, boxHeight: 22),
              ],
            ),
            const SizedBox(height: 2),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Text('$giftName$quantityText', softWrap: true,
                    style: const TextStyle(color: Color(0xFFFF36C9),
                      fontSize: historyFontSize, fontWeight: FontWeight.w800,
                      height: 1.2, shadows: [Shadow(color: Colors.black54, blurRadius: 2)])),
                ),
                const SizedBox(width: 8),
                ClipRRect(
                  borderRadius: BorderRadius.circular(5),
                  child: giftImage.startsWith('http')
                    ? Image.network(giftImage, width: 40, height: 40, fit: BoxFit.contain,
                        errorBuilder: (_, __, ___) => SizedBox(width: 40, height: 40,
                          child: Center(child: Text(fallbackEmoji, style: const TextStyle(fontSize: 27)))))
                    : SizedBox(width: 40, height: 40,
                        child: Center(child: Text(fallbackEmoji, style: const TextStyle(fontSize: 27)))),
                ),
              ],
            ),
          ],
        ),
      );
    }

    final isRoyalBubble = _activeChatBubbleKey.toLowerCase().contains('royal');
    final isVipBubble = _activeChatBubbleKey.toLowerCase().contains('vip');
    final bubbleBorderColors = isRoyalBubble
        ? const [Color(0xFFFFE08A), Color(0xFFFFA62B), Color(0xFFFF65B8), Color(0xFFFFE08A)]
        : isVipBubble
            ? const [Color(0xFFFF69D2), Color(0xFF8E65FF), Color(0xFF40E8FF), Color(0xFFFF69D2)]
            : const [Color(0xFFFFB34D), Color(0xFFFF75B9), Color(0xFF9B72FF), Color(0xFF36CFFF), Color(0xFFFF75D5), Color(0xFFFFB34D)];
    final bubbleFillColors = isRoyalBubble
        ? const [Color(0xFF28133D), Color(0xFF4B1E55), Color(0xFF8A3B48), Color(0xFFFF8A25)]
        : isVipBubble
            ? const [Color(0xFF160B46), Color(0xFF32105E), Color(0xFF153B70), Color(0xFF5A1C63)]
            : const [Color(0xFF071A55), Color(0xFF171044), Color(0xFF102B70), Color(0xFF251344), Color(0xFFB83C50), Color(0xFFFF8A25)];
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 4),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Container(
          width: 42, height: 42,
          decoration: BoxDecoration(shape: BoxShape.circle,
            border: Border.all(color: const Color(0xFFFFD15B), width: 1.6)),
          child: ClipOval(
            child: Material(color: Colors.transparent, child: InkWell(
              onTap: () => widget.onOpenMiniProfile?.call({
                'id': m['user_id'] ?? m['sender_id'] ?? m['userId'],
                'public_uid': m['public_uid'] ?? m['sender_public_uid'],
                'display_name': m['sender_name'] ?? name,
                'username': m['sender_username'] ?? m['sender_name'] ?? name,
                'avatar_url': avatar,
                'room_role': m['room_role'] ?? m['role'] ?? 'member',
                'gender': m['gender'],
                'country': m['country'],
                'country_flag': m['country_flag'] ?? m['flag'] ?? m['country_emoji'],
                'wealth_level': m['wealth_level'],
                'wealth_level_icon_url': m['wealth_level_icon_url'],
                'charm_level': m['charm_level'],
                'charm_level_icon_url': m['charm_level_icon_url'],
                'agency_name': m['agency_name'], 'agency_id': m['agency_id'],
                'agency_country_flag': m['agency_country_flag'], 'agency_avatar_url': m['agency_avatar_url'],
              }),
              child: avatar.isNotEmpty
                ? Image.network(avatar, fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => const Icon(Icons.person, color: Color(0xFFFFD15B)))
                : const Icon(Icons.person, color: Color(0xFFFFD15B)),
            )),
          ),
        ),
        const SizedBox(width: 9),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            Expanded(child: _MindoRoleMarqueeName(name: name,
              isOwner: (m['room_role'] ?? m['role'])?.toString().toLowerCase() == 'owner',
              isAdmin: ['admin', 'moderator'].contains((m['room_role'] ?? m['role'])?.toString().toLowerCase()),
              fontSize: 16, height: 23)),
            const SizedBox(width: 4),
            _level('W ${m['wealth_level'] ?? 1}', m['wealth_level_icon_url']?.toString(), const Color(0xFFC18BFF)),
            const SizedBox(width: 3),
            _level('C ${m['charm_level'] ?? 1}', m['charm_level_icon_url']?.toString(), const Color(0xFFFF70B7)),
          ]),
          const SizedBox(height: 5),
          Align(
            alignment: Alignment.centerLeft,
            child: ConstrainedBox(
              // Keep short messages compact; longer messages naturally wrap
              // and grow vertically without exceeding the available room width.
              constraints: BoxConstraints(
                maxWidth: MediaQuery.of(context).size.width * .60,
              ),
              child: Container(
                padding: const EdgeInsets.all(2.2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(19),
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: bubbleBorderColors,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF6B55FF).withOpacity(.34),
                      blurRadius: 11,
                      spreadRadius: .7,
                    ),
                    BoxShadow(
                      color: const Color(0xFFFF7B42).withOpacity(.22),
                      blurRadius: 13,
                      spreadRadius: .5,
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16.8),
                  child: Stack(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: bubbleFillColors,
                          ),
                        ),
                        child: Text(
                          (m['body'] ?? '').toString(),
                          softWrap: true,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                            height: 1.25,
                            shadows: [
                              Shadow(color: Colors.black54, blurRadius: 3),
                            ],
                          ),
                        ),
                      ),
                      // Subtle star glints reproduce the approved cosmic
                      // bubble texture; decorative only, with no corner flames.
                      const Positioned(
                        top: 5,
                        right: 9,
                        child: Icon(
                          Icons.auto_awesome,
                          size: 8,
                          color: Color(0x99FFFFFF),
                        ),
                      ),
                      const Positioned(
                        bottom: 5,
                        left: 8,
                        child: Icon(
                          Icons.auto_awesome,
                          size: 7,
                          color: Color(0x88A9DFFF),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ])),
      ]),
    );
  }

  List<Map<String, dynamic>> _visibleFeedItems() {
    final items = <Map<String, dynamic>>[];
    // The system notice is the first item in the All feed, not a separate
    // widget above the ListView. It therefore scrolls naturally with chat,
    // gifts and entry events and never jumps when the first chat arrives.
    final hasSystemNotice = widget.selectedFeed == 'All' &&
        widget.systemNotice.trim().isNotEmpty;
    if (widget.selectedFeed != 'Gift') {
      items.addAll(_messages.map((m) => {...m, '_feed_type': 'chat'}));
    }
    if (widget.selectedFeed != 'Chat') {
      items.addAll(widget.giftEvents.map((event) {
        final sender = (event['sender_name'] ?? event['sender_username'] ?? 'Someone').toString();
        final receiver = (event['receiver_name'] ?? event['receiver_username'] ?? 'the room').toString();
        final gift = (event['gift_name'] ?? event['name'] ?? 'a gift').toString();
        final quantity = (int.tryParse('${event['quantity'] ?? 1}') ?? 1).clamp(1, 999999);
        final explicitEmoji = (event['gift_emoji'] ?? event['emoji'] ?? '').toString().trim();
        final giftEmoji = explicitEmoji.isNotEmpty
            ? explicitEmoji
            : (gift.toLowerCase().contains('rose') ? '🌹' : '🎁');
        final quantityText = quantity > 1 ? ' ×$quantity' : '';
        return <String, dynamic>{
          'id': 'gift-${event['id'] ?? event.hashCode}',
          'created_at': event['created_at'] ?? event['event_at'] ?? event['timestamp'],
          'body': 'sent $gift $giftEmoji$quantityText to $receiver',
          'sender_name': sender,
          'sender_avatar': (event['sender_avatar'] ?? event['sender_avatar_url'] ?? '').toString(),
          'receiver_name': receiver,
          'gift_name': gift,
          'quantity': quantity,
          'gift_image': (event['gift_image'] ?? event['image_url'] ?? event['gift_image_url'] ?? '').toString(),
          'gift_emoji': giftEmoji,
          'is_gift': true,
          '_feed_type': 'gift',
        };
      }));
    }
    // Room entries join the same feed as chat and gifts. This means an entry
    // received while people are chatting is inserted at its event-time place
    // in the conversation instead of being pinned above the whole chat.
    if (widget.selectedFeed == 'All') {
      items.addAll(widget.entryEvents.map((event) => <String, dynamic>{
        'id': 'room-entry-${event['id'] ?? event.hashCode}',
        'created_at': event['created_at'] ?? event['event_at'] ?? event['timestamp'],
        'event_seq': event['event_seq'],
        'sender_name': (event['display_name'] ?? event['sender_name'] ?? 'Someone').toString(),
        'sender_avatar': (event['sender_avatar'] ?? event['sender_avatar_url'] ?? '').toString(),
        'sender_id': event['user_id'] ?? event['sender_id'] ?? event['id_user'],
        'user_id': event['user_id'] ?? event['sender_id'] ?? event['id_user'],
        'public_uid': event['public_uid'] ?? event['sender_public_uid'],
        'room_role': event['room_role'] ?? event['role'] ?? 'member',
        'body': 'entered the room',
        'is_room_entry': true,
        '_feed_type': 'entry',
      }));
    }

    // Sort all supported room activity by the server event timestamp. Stable
    // ordering is retained for equal/missing timestamps so events do not jump
    // around during the two-second polling refresh.
    DateTime? eventTime(Map<String, dynamic> item) {
      final raw = item['created_at'] ?? item['event_at'] ?? item['timestamp'] ?? item['sent_at'];
      if (raw is DateTime) return raw;
      if (raw is num) {
        final value = raw.toInt();
        return DateTime.fromMillisecondsSinceEpoch(value < 1000000000000 ? value * 1000 : value);
      }
      if (raw != null) return DateTime.tryParse(raw.toString());
      return null;
    }
    final indexed = items.asMap().entries.toList();
    indexed.sort((a, b) {
      final ta = eventTime(a.value);
      final tb = eventTime(b.value);
      if (ta == null && tb == null) return a.key.compareTo(b.key);
      if (ta == null) return 1;
      if (tb == null) return -1;
      final comparison = ta.compareTo(tb);
      return comparison != 0 ? comparison : a.key.compareTo(b.key);
    });
    final orderedItems = indexed.map((entry) => entry.value).toList();
    if (hasSystemNotice) {
      orderedItems.insert(0, {
        'id': 'mindo-system-notice',
        'body': widget.systemNotice.trim(),
        'is_system_notice': true,
        '_feed_type': 'system',
      });
    }
    return orderedItems;
  }

  @override
  Widget build(BuildContext context) {
    // Room messages are rendered in the room itself; the composer remains the composer remains
    // the final child so it sits directly against the keyboard edge.
    return Material(
      color: Colors.transparent,
      child: Column(
        mainAxisSize: MainAxisSize.max,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Chat, room-entry and gift activity now share one chronological
          // ListView; incoming entries appear between the messages around
          // their event time and never scroll independently in a pinned area.
          Expanded(
            child: _loading && _messages.isEmpty
                ? const SizedBox.shrink()
                : Builder(
                    builder: (context) {
                      final feedItems = _visibleFeedItems();
                      return ListView.builder(
                        controller: _scroll,
                        reverse: false,
                        shrinkWrap: false,
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 0),
                        itemCount: feedItems.length,
                        itemBuilder: (context, index) => _row(feedItems[index]),
                      );
                    },
                  ),
          ),
          if (widget.showComposer)
            TapRegion(
              onTapOutside: (_) => widget.onTapOutside?.call(),
              child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: _royalKeyboardTheme
                      ? const [Color(0xFF1C1020), Color(0xFF09070D), Color(0xFF211326), Color(0xFF08060B)]
                      : _sapphireKeyboardTheme
                          ? const [Color(0xFF08264C), Color(0xFF030B1C), Color(0xFF0B3260), Color(0xFF041126)]
                          : const [Color(0xFF21051F), Color(0xFF10072C), Color(0xFF071A3B), Color(0xFF18052A)],
                ),
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 9, 12, 7),
                  child: Container(
                    height: 56,
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(30),
                      gradient: LinearGradient(
                        begin: Alignment.centerLeft,
                        end: Alignment.centerRight,
                        colors: _royalKeyboardTheme
                            ? const [Color(0xFFFFE7A0), Color(0xFFC88924), Color(0xFFFFD76A)]
                            : _sapphireKeyboardTheme
                                ? const [Color(0xFFFFE7A0), Color(0xFFB87922), Color(0xFF25B8FF), Color(0xFFFFD45C)]
                                : const [Color(0xFFFF2CCB), Color(0xFF5D5BFF), Color(0xFF00E6C2), Color(0xFFFFD52E), Color(0xFFFF2CCB)],
                      ),
                      boxShadow: _royalKeyboardTheme || _sapphireKeyboardTheme
                          ? [BoxShadow(color: (_sapphireKeyboardTheme ? const Color(0xFF25B8FF) : const Color(0xFFFFC34D)).withOpacity(.28), blurRadius: 12, spreadRadius: 1)]
                          : [
                              BoxShadow(color: const Color(0xFFFF28D7).withOpacity(.30), blurRadius: 14, spreadRadius: 1),
                              BoxShadow(color: const Color(0xFF00C8FF).withOpacity(.18), blurRadius: 18, spreadRadius: 1),
                            ],
                    ),
                    padding: const EdgeInsets.all(2.5),
                    child: Container(
                      decoration: BoxDecoration(
                        color: _royalKeyboardTheme ? const Color(0xFF100817) : _sapphireKeyboardTheme ? const Color(0xFF041329) : const Color(0xFF10091F),
                        borderRadius: BorderRadius.circular(27),
                      ),
                      child: Row(children: [
                        const SizedBox(width: 17),
                        Expanded(
                          child: TextField(
                            controller: _controller,
                            focusNode: _inputFocus,
                            keyboardType: TextInputType.none,
                            textDirection: _keyboardTextDirection,
                            textAlign: _keyboardTextDirection == TextDirection.rtl ? TextAlign.right : TextAlign.left,
                            readOnly: true,
                            showCursor: true,
                            maxLines: 1,
                            style: const TextStyle(color: Colors.white, fontSize: 16),
                            decoration: const InputDecoration(
                              hintText: 'Type a message...',
                              hintStyle: TextStyle(color: Colors.white70),
                              border: InputBorder.none,
                              isDense: true,
                            ),
                          ),
                        ),
                        IconButton(
                          onPressed: _send,
                          icon: const Icon(
                            Icons.send_rounded,
                            color: Color(0xFFFFD400),
                            size: 29,
                          ),
                        ),
                      ]),
                    ),
                  ),
                ),
                _mindoKeyboard(),
              ]),
            ),
            ),
        ],
      ),
    );
  }

}

class VoiceRoomScreen
    extends StatefulWidget {
  final String roomId;
    final String token;
  final String roomName;
  final int seatCount;
    final String ownerPublicUid;
    final String? coverImageUrl;

  const VoiceRoomScreen({
    super.key,
    required this.roomId,
      required this.token,
    required this.roomName,
    required this.seatCount,
    required this.ownerPublicUid,
      this.coverImageUrl,
  });

  @override
  State<VoiceRoomScreen> createState() =>
      _VoiceRoomScreenState();
}

class _VoiceRoomScreenState
    extends State<VoiceRoomScreen> with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  final GlobalKey<_RoomChatSheetState> _roomChatKey = GlobalKey<_RoomChatSheetState>();
  bool _roomChatOpen = false;
  bool _roomCustomEmojiOpen = false;
  bool _roomChatKeyboardWasVisible = false;
  Timer? _roomChatMetricsDebounce;
  bool _isRoomFollowed = false;
  bool _roomFollowLoading = false;
  bool microphoneOn = false;
  bool _startMicEnabled = false;
  bool speakerOn = true;
  Room? _liveKitRoom;
  EventsListener<RoomEvent>? _liveKitEvents;
  final Set<String> _activeSpeakerIds = <String>{};
  // LiveKit Ingress publishes each DJ stream as a separate participant whose
  // identity is `mindo-dj-<userId>`. Keep these separate from mic speakers so
  // a user's DJ waves still animate even when their microphone is muted.
  final Set<String> _activeDjMusicUserIds = <String>{};
  late final AnimationController _voiceWaveController;
  bool _liveKitConnecting = false;
  bool _isMinimizingRoom = false;
  bool _isExitingRoom = false;
  bool _liveKitCanPublish = false;
  bool _liveKitStarted = false;
  String? _liveKitError;
  Timer? _presenceHeartbeat;
  Timer? _reactionPoll;
  Timer? _giftPoll;
  Timer? _seatPoll;
  Timer? _roomCoinPoll;
  Timer? _roomSystemNoticePoll;
  Timer? _giftOverlayTimer;
  int _roomTotalCoins = 0;
  bool _presenceStarted = false;
  bool _giftEventsInitialized = false;
  final Set<String> _seenGiftEventIds = <String>{};
  final List<Map<String, dynamic>> _giftEventQueue = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> _roomGiftFeed = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> _roomEntryFeed = <Map<String, dynamic>>[];
  final Set<String> _seenRoomEntryIds = <String>{};
  Timer? _entryPoll;
  bool _entryPollInFlight = false;
  bool _entryQueueDraining = false;
  final List<Map<String, dynamic>> _pendingRoomEntryEvents = <Map<String, dynamic>>[];
  int? _roomEntrySessionSinceMillis;
  String? _roomEntrySessionEventId;
  String _roomFeedTab = 'All';
  String _roomSystemNotice = '';
  Map<String, dynamic>? _activeGiftEvent;
  final AudioPlayer _giftAudioPlayer = AudioPlayer();
  int _lastReactionId = 0;
  final Map<String, String> _activeReactions = {};
  final Map<String, Timer> _reactionTimers = {};
  List<String> _roomEmojis = ['😀','😍','😂','🥰','😎','😭','😘','🤗','👏','❤️','🔥','👍','🎉','🥳','😜','💖'];
  bool _loadingSeatRequests = false;

  // Room theme selection: catalogue images are served by signed R2 URLs.
  int _selectedMindoTheme = 0;
  File? _selectedCustomRoomTheme;
  String? _selectedRemoteRoomThemeUrl;
  String? _selectedRemoteRoomThemeId;

  Future<void> _loadSavedRoomTheme() async {
    try {
      final saved = await api.getSelectedRoomTheme(widget.token);
      if (!mounted || saved == null) return;
      final url = saved['image_url']?.toString();
      if (url != null && url.isNotEmpty) setState(() { _selectedRemoteRoomThemeUrl = url; _selectedRemoteRoomThemeId = saved['id']?.toString(); });
    } catch (e) { debugPrint('Saved room theme load failed: $e'); }
  }

  Future<void> _openRoomThemeScreen() async {
    await Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => MindoRoomThemeScreen(
          token: widget.token,
          selectedMindoTheme: _selectedMindoTheme,
          onApplyMindoTheme: (index) {
            setState(() {
              _selectedMindoTheme = index;
              _selectedCustomRoomTheme = null;
              _selectedRemoteRoomThemeUrl = null;
              _selectedRemoteRoomThemeId = null;
            });
          },
          onApplyRemoteTheme: (id, url) async {
            try { await api.applyRoomTheme(widget.token, id); } catch (e) { if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save theme: $e'))); return; }
            if (!mounted) return;
            setState(() {
              _selectedCustomRoomTheme = null;
              _selectedRemoteRoomThemeUrl = url;
              _selectedRemoteRoomThemeId = id;
            });
          },
        ),
      ),
    );
  }

  Future<void> _loadRoomSystemNotice() async {
    try {
      final result = await api.getRoomSystemNotice(widget.token, widget.roomId);
      final notice = (result['message'] ?? '').toString();
      if (mounted && notice != _roomSystemNotice) {
        setState(() => _roomSystemNotice = notice);
      }
    } catch (e) {
      debugPrint('Room system notice refresh failed: $e');
    }
  }

  Future<void> _loadRoomTotalCoins() async {
    try {
      final result = await api.getRoomDailyCoins(widget.token, widget.roomId);
      final rawCoins = result['total_coins'] ?? 0;
      final total = rawCoins is num
          ? rawCoins.toInt()
          : int.tryParse(rawCoins.toString()) ?? 0;
      if (mounted && total != _roomTotalCoins) {
        setState(() => _roomTotalCoins = total);
      }
    } catch (e) {
      debugPrint('Room daily coin refresh failed: $e');
    }
  }

  String _formatRoomTotalCoins(int value) {
    String compact(double number) =>
        number.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
    if (value >= 1000000) return '${compact(value / 1000000)}M';
    if (value >= 1000) return '${compact(value / 1000)}K';
    return value.toString();
  }

  Future<void> _loadRoomFollowStatus() async {
    try {
      final rooms = await api.getFollowedRooms(widget.token);
      final followed = rooms.any((room) =>
          (room['id'] ?? room['room_id'] ?? '').toString() == widget.roomId);
      if (mounted) setState(() => _isRoomFollowed = followed);
    } catch (e) {
      debugPrint('Room follow status load failed: $e');
    }
  }

  Future<void> _toggleRoomFollowFromHeader() async {
    if (_roomFollowLoading) return;
    setState(() => _roomFollowLoading = true);
    try {
      final following = await api.toggleRoomFollow(widget.token, widget.roomId);
      if (!mounted) return;
      setState(() => _isRoomFollowed = following);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(following ? 'Room added to Follow' : 'Room removed from Follow'),
        duration: const Duration(seconds: 2),
      ));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not update Follow: $e')),
      );
    } finally {
      if (mounted) setState(() => _roomFollowLoading = false);
    }
  }

  bool get _hasApprovedMicSeat {
    if (currentUserId == null) return false;
    for (final entry in seatMembers.entries) {
      if (entry.key <= widget.seatCount &&
          entry.value['id']?.toString() == currentUserId) {
        return true;
      }
    }
    return false;
  }

  void _listenToLiveKitSpeaking(Room room) {
    _liveKitEvents?.dispose();
    final listener = room.createListener();
    _liveKitEvents = listener;
    listener
      ..on<ActiveSpeakersChangedEvent>((event) {
        final ids = <String>{};
        final djUserIds = <String>{};
        for (final participant in event.speakers) {
          final identity = participant.identity.trim();
          if (identity.isEmpty) continue;
          const djPrefix = 'mindo-dj-';
          if (identity.startsWith(djPrefix)) {
            final userId = identity.substring(djPrefix.length).trim();
            if (userId.isNotEmpty) djUserIds.add(userId);
          } else {
            ids.add(identity);
          }
        }
        if (!microphoneOn) {
          final localIdentity = room.localParticipant?.identity;
          if (localIdentity != null) ids.remove(localIdentity);
        }
        if (!mounted ||
            (_activeSpeakerIds.length == ids.length &&
                _activeSpeakerIds.containsAll(ids) &&
                _activeDjMusicUserIds.length == djUserIds.length &&
                _activeDjMusicUserIds.containsAll(djUserIds))) {
          return;
        }
        setState(() {
          _activeSpeakerIds
            ..clear()
            ..addAll(ids);
          _activeDjMusicUserIds
            ..clear()
            ..addAll(djUserIds);
        });
      })
      ..on<TrackSubscribedEvent>((event) async {
        if (event.track is RemoteAudioTrack) {
          try {
            if (speakerOn) {
              await event.track.enable();
            } else {
              await event.track.disable();
            }
          } catch (e) {
            debugPrint('Applying room speaker state to newly subscribed audio failed: $e');
          }
        }
      });
  }

  bool _memberIsSpeaking(Map<String, dynamic> member) {
    final id = member['id']?.toString() ?? '';
    if (id.isEmpty) return false;

    // A DJ's music is a separate LiveKit Ingress participant, not the user's
    // microphone participant. Show the same seat waves for either source.
    final djMusicActive = _activeDjMusicUserIds.contains(id);
    if (id == currentUserId) {
      return microphoneOn || djMusicActive;
    }
    return _activeSpeakerIds.contains(id) || djMusicActive;
  }

  Future<void> _applyLocalSpeakerMute(Room room) async {
    for (final participant in room.remoteParticipants.values) {
      for (final publication in participant.audioTrackPublications) {
        final track = publication.track;
        if (track is RemoteAudioTrack) {
          if (speakerOn) {
            await track.enable();
          } else {
            await track.disable();
          }
        }
      }
    }
  }

  Future<void> _toggleRoomSpeaker() async {
    final room = _liveKitRoom;
    if (room == null || !_liveKitStarted) {
      // Do not show transient connection popups; connection starts on room entry.
      return;
    }
    final next = !speakerOn;
    try {
      // This mutes/unmutes incoming audio only on this device. It does not
      // change any other participant's audio or microphone.
      for (final participant in room.remoteParticipants.values) {
        for (final publication in participant.audioTrackPublications) {
          final track = publication.track;
          if (track is RemoteAudioTrack) {
            if (next) {
              await track.enable();
            } else {
              await track.disable();
            }
          }
        }
      }
      if (mounted) setState(() => speakerOn = next);
    } catch (e) {
      debugPrint('LiveKit local audio mute toggle failed: $e');
      _roomMessage('Room audio could not be changed.');
    }
  }

  Future<void> _connectLiveKit({bool forceReconnect = false}) async {
    if (_liveKitConnecting || !mounted || !_presenceStarted) return;
    _liveKitConnecting = true;
    if (mounted) {
      setState(() => _liveKitError = null);
    }
    try {
      final credentials =
          await api.getLiveKitToken(widget.token, widget.roomId);
      final serverUrl = (credentials['serverUrl'] ?? '').toString().trim();
      final liveKitToken = (credentials['token'] ?? '').toString().trim();
      final canPublish = credentials['canPublish'] == true;

      if (serverUrl.isEmpty || liveKitToken.isEmpty) {
        throw Exception(
          'Server did not return LiveKit URL/token. Check Render LiveKit environment variables.',
        );
      }
      if (!serverUrl.startsWith('wss://') && !serverUrl.startsWith('ws://')) {
        throw Exception('Invalid LiveKit URL returned by server: $serverUrl');
      }

      final existing = _liveKitRoom;
      if (existing != null &&
          _liveKitStarted &&
          !forceReconnect &&
          canPublish == _liveKitCanPublish) {
        return;
      }
      if (existing != null) {
        _liveKitRoom = null;
        _liveKitStarted = false;
        try {
          await existing.disconnect();
        } catch (_) {}
      }

      // Never request permissions inside a room. Login/Create Account handle
      // all required permissions. Start unmuted on first entry, and preserve
      // the user's current mic state if a seat change forces a LiveKit reconnect.
      final micPermission = await Permission.microphone.status;
      final wasAlreadyConnected = existing != null;
      final shouldRestoreMic = wasAlreadyConnected ? microphoneOn : true;

      final room = Room();
      try {
        await room
            .connect(serverUrl, liveKitToken)
            .timeout(const Duration(seconds: 20));
        _startMicEnabled = shouldRestoreMic && micPermission.isGranted && canPublish && !_currentUserSeatIsMuted;
        if (_startMicEnabled) {
          await room.localParticipant
              ?.setMicrophoneEnabled(true)
              .timeout(const Duration(seconds: 10));
        }
      } catch (_) {
        try {
          await room.disconnect();
        } catch (_) {}
        rethrow;
      }

      if (!mounted) {
        await room.disconnect();
        return;
      }
      _liveKitRoom = room;
      _liveKitCanPublish = canPublish;
      _liveKitStarted = true;
      _liveKitError = null;
      _listenToLiveKitSpeaking(room);
      await _applyLocalSpeakerMute(room);
      setState(() => microphoneOn = _startMicEnabled);
    } catch (e) {
      final detail = e.toString().replaceFirst('Exception: ', '').trim();
      debugPrint('LiveKit connection failed: $detail');
      if (mounted) {
        setState(() => _liveKitError = detail);
        // Keep the failure in diagnostics/state without interrupting the room UI.
      }
    } finally {
      _liveKitConnecting = false;
    }
  }

  Future<void> _toggleRoomMicrophone() async {
    // A seat mute lock is authoritative even if a reconnect or delayed state
    // update temporarily leaves the local mic UI looking enabled.
    if (_currentUserSeatIsMuted) {
      final activeRoom = _liveKitRoom;
      try {
        await activeRoom?.localParticipant?.setMicrophoneEnabled(false);
      } catch (e) {
        debugPrint('Enforcing muted seat failed: $e');
      }
      if (mounted) setState(() => microphoneOn = false);
      _roomMessage('This seat is muted by the room owner or moderator.');
      return;
    }
    var room = _liveKitRoom;
    if (room == null || !_liveKitStarted) {
      if (_liveKitConnecting) return;
      await _connectLiveKit();
      room = _liveKitRoom;
      if (room == null || !_liveKitStarted) {
        _roomMessage(
          _liveKitError ?? 'Voice could not connect. Check your internet and try again.',
        );
        return;
      }
    }


    final next = !microphoneOn;
    if (next) {
      final ownSeatEntry = seatMembers.entries.where((entry) =>
        entry.value['id']?.toString() == currentUserId
      ).cast<MapEntry<int, Map<String, dynamic>>?>().firstWhere(
        (entry) => entry != null,
        orElse: () => null,
      );
      if (ownSeatEntry != null && mutedSeatNumbers.contains(ownSeatEntry.key)) {
        _roomMessage('Your seat microphone is muted by the room owner or moderator.');
        return;
      }
    }
    try {
      if (next) {
        // Permission is requested on Login/Create Account only.
        // In-room controls must never trigger an Android permission prompt.
        final status = await Permission.microphone.status;
        if (!status.isGranted) {
          _roomMessage(
            'Microphone permission is not enabled. Please enable it from app settings and log in again.',
          );
          return;
        }
      }
      await room.localParticipant?.setMicrophoneEnabled(next);
      if (mounted) setState(() => microphoneOn = next);
    } catch (e) {
      debugPrint('LiveKit microphone toggle failed: $e');
      _roomMessage('Microphone could not be changed: $e');
    }
  }

  Future<void> _disconnectLiveKit() async {
    final room = _liveKitRoom;
    _liveKitRoom = null;
    _liveKitStarted = false;
    _liveKitCanPublish = false;
    _liveKitEvents?.dispose();
    _liveKitEvents = null;
    _activeSpeakerIds.clear();
    _activeDjMusicUserIds.clear();
    microphoneOn = false;
    if (room != null) {
      try {
        await room.localParticipant?.setMicrophoneEnabled(false);
        await room.disconnect();
      } catch (e) {
        debugPrint('LiveKit disconnect failed: $e');
      }
    }
  }

  Future<void> _startPresence() async {
    try {
      // Each room visit has its own event window. Capture it before the
      // presence request so this user's own entry event is included, while
      // older entries from previous visits are never replayed.
      final presenceResult = await api.startRoomPresence(widget.token, widget.roomId);
      final entryEvent = presenceResult['entry_event'];
      final createdAt = entryEvent is Map ? DateTime.tryParse('${entryEvent['created_at'] ?? ''}') : null;
      _roomEntrySessionSinceMillis = createdAt?.millisecondsSinceEpoch ??
          DateTime.now().millisecondsSinceEpoch;
      _roomEntrySessionEventId = (entryEvent is Map ? entryEvent['id'] : null)?.toString();
      if (!mounted) {
        await api.endRoomPresence(widget.token, widget.roomId);
        return;
      }
      _presenceStarted = true;
      _pollRoomEntryEvents();
      _entryPoll?.cancel();
      // Frequent lightweight polling keeps separate room-entry events close to real time.
      _entryPoll = Timer.periodic(const Duration(milliseconds: 350), (_) => _pollRoomEntryEvents());
      await _connectLiveKit();
      _presenceHeartbeat?.cancel();
      _presenceHeartbeat = Timer.periodic(const Duration(seconds: 30), (_) async {
        try { await api.heartbeatRoomPresence(widget.token, widget.roomId); } catch (e) { debugPrint('Presence heartbeat failed: $e'); }
      });
    } catch (e) { debugPrint('Room presence start failed: $e'); }
  }

  Future<void> _endPresence() async {
    _presenceHeartbeat?.cancel();
    _entryPoll?.cancel();
    _pendingRoomEntryEvents.clear();
    _reactionPoll?.cancel();
    _giftPoll?.cancel();
    _seatPoll?.cancel();
    _roomCoinPoll?.cancel();
    _roomSystemNoticePoll?.cancel();
    _giftOverlayTimer?.cancel();
    _giftAudioPlayer.stop();
    for (final timer in _reactionTimers.values) { timer.cancel(); }
    await _disconnectLiveKit();
    if (_presenceStarted) {
      _presenceStarted = false;
      try { await api.endRoomPresence(widget.token, widget.roomId); } catch (e) { debugPrint('Room presence end failed: $e'); }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive ||
        state == AppLifecycleState.detached) {
      // Screen lock/background: stop publishing the local mic, but keep the
      // LiveKit room connected so incoming speaker audio can continue.
      final room = _liveKitRoom;
      room?.localParticipant?.setMicrophoneEnabled(false).catchError((e) {
        debugPrint('Stopping microphone while app is backgrounded failed: $e');
      });
      if (mounted && microphoneOn) setState(() => microphoneOn = false);
    } else if (state == AppLifecycleState.resumed) {
      // Do not auto-enable the microphone after the phone is unlocked.
      WakelockPlus.enable();
    }
  }

  Future<void> _exitRoomToHome() async {
    if (_isExitingRoom || !mounted) return;
    _isExitingRoom = true;

    // Leave the room directly. Keep server seat/presence cleanup and
    // LiveKit disconnect, but do not show an extra confirmation popup.
    try {
      await api.leaveRoom(widget.token, widget.roomId);
    } catch (e) {
      debugPrint('Room leave request failed: $e');
    }

    await _endPresence();
    await WakelockPlus.disable();
    if (!mounted) return;

    // The room is pushed on top of HomeScreen; pop only this route so the
    // existing Home/Rooms state is revealed without rebuilding or flashing
    // an intermediate room screen.
    final navigator = Navigator.of(context);
    final currentRoute = ModalRoute.of(context);
    if (currentRoute != null && navigator.canPop()) {
      // Remove this room route immediately so Home is revealed without a
      // reverse transition or an intermediate screen flash.
      navigator.removeRoute(currentRoute);
    }
  }

  Future<void> _minimizeRoom() async {
    if (_isMinimizingRoom || !mounted) return;
    _isMinimizingRoom = true;
    await WakelockPlus.disable();
    if (!mounted) {
      _isMinimizingRoom = false;
      return;
    }

    // If another room is already minimized, update that same floating window
    // and return to its existing Home route instead of pushing another one.
    if (_mindoMinimizedRoom.value != null) {
      _mindoMinimizedRoom.value = _MindoMinimizedRoomData(
        widget.coverImageUrl ?? '',
        widget.roomId,
      );
      final navigator = Navigator.of(context);
      if (navigator.canPop()) {
        navigator.pop();
      }
      if (mounted) {
        await WakelockPlus.enable();
        _isMinimizingRoom = false;
      }
      return;
    }

    await Navigator.of(context).push<void>(PageRouteBuilder<void>(
      pageBuilder: (routeContext, animation, secondaryAnimation) => HomeScreen(
        token: widget.token,
        minimizedRoomCoverUrl: widget.coverImageUrl ?? '',
        minimizedRoomId: widget.roomId,
      ),
      transitionDuration: const Duration(milliseconds: 320),
      reverseTransitionDuration: const Duration(milliseconds: 260),
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: Curves.easeOutCubic,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0, 0.035),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    ));
    if (mounted) {
      await WakelockPlus.enable();
      _isMinimizingRoom = false;
    }
  }

  String _flag(String country) {
    const isoCodes = <String, String>{
      "Afghanistan": "AF",
      "Albania": "AL",
      "Algeria": "DZ",
      "American Samoa": "AS",
      "Andorra": "AD",
      "Angola": "AO",
      "Anguilla": "AI",
      "Antarctica": "AQ",
      "Antigua and Barbuda": "AG",
      "Argentina": "AR",
      "Armenia": "AM",
      "Aruba": "AW",
      "Australia": "AU",
      "Austria": "AT",
      "Azerbaijan": "AZ",
      "Bahamas": "BS",
      "Bahrain": "BH",
      "Bangladesh": "BD",
      "Barbados": "BB",
      "Belarus": "BY",
      "Belgium": "BE",
      "Belize": "BZ",
      "Benin": "BJ",
      "Bermuda": "BM",
      "Bhutan": "BT",
      "Bolivia": "BO",
      "Bolivia, Plurinational State of": "BO",
      "Bonaire, Sint Eustatius and Saba": "BQ",
      "Bosnia and Herzegovina": "BA",
      "Botswana": "BW",
      "Bouvet Island": "BV",
      "Brazil": "BR",
      "British Indian Ocean Territory": "IO",
      "Brunei": "BN",
      "Brunei Darussalam": "BN",
      "Bulgaria": "BG",
      "Burkina Faso": "BF",
      "Burundi": "BI",
      "Cabo Verde": "CV",
      "Cambodia": "KH",
      "Cameroon": "CM",
      "Canada": "CA",
      "Cayman Islands": "KY",
      "Central African Republic": "CF",
      "Chad": "TD",
      "Chile": "CL",
      "China": "CN",
      "Christmas Island": "CX",
      "Cocos (Keeling) Islands": "CC",
      "Colombia": "CO",
      "Comoros": "KM",
      "Congo": "CG",
      "Congo, The Democratic Republic of the": "CD",
      "Cook Islands": "CK",
      "Costa Rica": "CR",
      "Croatia": "HR",
      "Cuba": "CU",
      "Curaçao": "CW",
      "Cyprus": "CY",
      "Czechia": "CZ",
      "Côte d'Ivoire": "CI",
      "Denmark": "DK",
      "Djibouti": "DJ",
      "Dominica": "DM",
      "Dominican Republic": "DO",
      "Ecuador": "EC",
      "Egypt": "EG",
      "El Salvador": "SV",
      "Equatorial Guinea": "GQ",
      "Eritrea": "ER",
      "Estonia": "EE",
      "Eswatini": "SZ",
      "Ethiopia": "ET",
      "Falkland Islands (Malvinas)": "FK",
      "Faroe Islands": "FO",
      "Fiji": "FJ",
      "Finland": "FI",
      "France": "FR",
      "French Guiana": "GF",
      "French Polynesia": "PF",
      "French Southern Territories": "TF",
      "Gabon": "GA",
      "Gambia": "GM",
      "Georgia": "GE",
      "Germany": "DE",
      "Ghana": "GH",
      "Gibraltar": "GI",
      "Greece": "GR",
      "Greenland": "GL",
      "Grenada": "GD",
      "Guadeloupe": "GP",
      "Guam": "GU",
      "Guatemala": "GT",
      "Guernsey": "GG",
      "Guinea": "GN",
      "Guinea-Bissau": "GW",
      "Guyana": "GY",
      "Haiti": "HT",
      "Heard Island and McDonald Islands": "HM",
      "Holy See (Vatican City State)": "VA",
      "Honduras": "HN",
      "Hong Kong": "HK",
      "Hungary": "HU",
      "Iceland": "IS",
      "India": "IN",
      "Indonesia": "ID",
      "Iran": "IR",
      "Iran, Islamic Republic of": "IR",
      "Iraq": "IQ",
      "Ireland": "IE",
      "Isle of Man": "IM",
      "Israel": "IL",
      "Italy": "IT",
      "Jamaica": "JM",
      "Japan": "JP",
      "Jersey": "JE",
      "Jordan": "JO",
      "Kazakhstan": "KZ",
      "Kenya": "KE",
      "Kiribati": "KI",
      "Korea, Democratic People's Republic of": "KP",
      "Korea, Republic of": "KR",
      "Kosovo": "XK",
      "Kuwait": "KW",
      "Kyrgyzstan": "KG",
      "Lao People's Democratic Republic": "LA",
      "Laos": "LA",
      "Latvia": "LV",
      "Lebanon": "LB",
      "Lesotho": "LS",
      "Liberia": "LR",
      "Libya": "LY",
      "Liechtenstein": "LI",
      "Lithuania": "LT",
      "Luxembourg": "LU",
      "Macao": "MO",
      "Madagascar": "MG",
      "Malawi": "MW",
      "Malaysia": "MY",
      "Maldives": "MV",
      "Mali": "ML",
      "Malta": "MT",
      "Marshall Islands": "MH",
      "Martinique": "MQ",
      "Mauritania": "MR",
      "Mauritius": "MU",
      "Mayotte": "YT",
      "Mexico": "MX",
      "Micronesia, Federated States of": "FM",
      "Moldova": "MD",
      "Moldova, Republic of": "MD",
      "Monaco": "MC",
      "Mongolia": "MN",
      "Montenegro": "ME",
      "Montserrat": "MS",
      "Morocco": "MA",
      "Mozambique": "MZ",
      "Myanmar": "MM",
      "Namibia": "NA",
      "Nauru": "NR",
      "Nepal": "NP",
      "Netherlands": "NL",
      "New Caledonia": "NC",
      "New Zealand": "NZ",
      "Nicaragua": "NI",
      "Niger": "NE",
      "Nigeria": "NG",
      "Niue": "NU",
      "Norfolk Island": "NF",
      "North Korea": "KP",
      "North Macedonia": "MK",
      "Northern Mariana Islands": "MP",
      "Norway": "NO",
      "Oman": "OM",
      "Pakistan": "PK",
      "Palau": "PW",
      "Palestine": "PS",
      "Palestine, State of": "PS",
      "Panama": "PA",
      "Papua New Guinea": "PG",
      "Paraguay": "PY",
      "Peru": "PE",
      "Philippines": "PH",
      "Pitcairn": "PN",
      "Poland": "PL",
      "Portugal": "PT",
      "Puerto Rico": "PR",
      "Qatar": "QA",
      "Romania": "RO",
      "Russia": "RU",
      "Russian Federation": "RU",
      "Rwanda": "RW",
      "Réunion": "RE",
      "Saint Barthélemy": "BL",
      "Saint Helena, Ascension and Tristan da Cunha": "SH",
      "Saint Kitts and Nevis": "KN",
      "Saint Lucia": "LC",
      "Saint Martin (French part)": "MF",
      "Saint Pierre and Miquelon": "PM",
      "Saint Vincent and the Grenadines": "VC",
      "Samoa": "WS",
      "San Marino": "SM",
      "Sao Tome and Principe": "ST",
      "Saudi Arabia": "SA",
      "Senegal": "SN",
      "Serbia": "RS",
      "Seychelles": "SC",
      "Sierra Leone": "SL",
      "Singapore": "SG",
      "Sint Maarten (Dutch part)": "SX",
      "Slovakia": "SK",
      "Slovenia": "SI",
      "Solomon Islands": "SB",
      "Somalia": "SO",
      "South Africa": "ZA",
      "South Georgia and the South Sandwich Islands": "GS",
      "South Korea": "KR",
      "South Sudan": "SS",
      "Spain": "ES",
      "Sri Lanka": "LK",
      "Sudan": "SD",
      "Suriname": "SR",
      "Svalbard and Jan Mayen": "SJ",
      "Sweden": "SE",
      "Switzerland": "CH",
      "Syria": "SY",
      "Syrian Arab Republic": "SY",
      "Taiwan": "TW",
      "Taiwan, Province of China": "TW",
      "Tajikistan": "TJ",
      "Tanzania": "TZ",
      "Tanzania, United Republic of": "TZ",
      "Thailand": "TH",
      "Timor-Leste": "TL",
      "Togo": "TG",
      "Tokelau": "TK",
      "Tonga": "TO",
      "Trinidad and Tobago": "TT",
      "Tunisia": "TN",
      "Turkey": "TR",
      "Turkmenistan": "TM",
      "Turks and Caicos Islands": "TC",
      "Tuvalu": "TV",
      "Türkiye": "TR",
      "UAE": "AE",
      "UK": "GB",
      "USA": "US",
      "Uganda": "UG",
      "Ukraine": "UA",
      "United Arab Emirates": "AE",
      "United Kingdom": "GB",
      "United States": "US",
      "United States Minor Outlying Islands": "UM",
      "United States of America": "US",
      "Uruguay": "UY",
      "Uzbekistan": "UZ",
      "Vanuatu": "VU",
      "Venezuela, Bolivarian Republic of": "VE",
      "Viet Nam": "VN",
      "Vietnam": "VN",
      "Virgin Islands, British": "VG",
      "Virgin Islands, U.S.": "VI",
      "Wallis and Futuna": "WF",
      "Western Sahara": "EH",
      "Yemen": "YE",
      "Zambia": "ZM",
      "Zimbabwe": "ZW",
      "Åland Islands": "AX"
    };
    final raw = country.trim();
    final code = (raw.length == 2 && RegExp(r'^[A-Za-z]{2}$').hasMatch(raw))
        ? raw.toUpperCase()
        : isoCodes[raw];
    if (code == null || code.length != 2) return '🌍';
    return String.fromCharCodes(code.codeUnits.map((unit) => 0x1F1E6 + unit - 65));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _roomChatMetricsDebounce?.cancel();
    WakelockPlus.disable();
    _voiceWaveController.dispose();
    _presenceHeartbeat?.cancel();
    _reactionPoll?.cancel();
    _giftPoll?.cancel();
    _seatPoll?.cancel();
    _roomCoinPoll?.cancel();
    _giftOverlayTimer?.cancel();
    _giftAudioPlayer.dispose();
    _disconnectLiveKit();
    if (_presenceStarted) { api.endRoomPresence(widget.token, widget.roomId).catchError((e) { debugPrint('Room presence cleanup failed: $e'); return <String, dynamic>{}; }); }
    super.dispose();
  }

final Map<int, Map<String, dynamic>> seatMembers = {};
final Set<int> mutedSeatNumbers = <int>{};
int roomMemberCount = 0;
int roomListenerCount = 0;
int roomOccupiedMemberCount = 0;
final Set<int> blockedSeatNumbers = <int>{};
String currentRoomRole = 'member';
String? currentUserId;
Map<String, dynamic>? currentRoomUser;

bool get _isRoomOwner => currentRoomRole == 'owner';
bool get _isRoomModerator => currentRoomRole == 'moderator';
bool get _canModerate => _isRoomOwner || _isRoomModerator;

int? get _currentUserSeatNumber {
  if (currentUserId == null) return null;
  for (final entry in seatMembers.entries) {
    if (entry.value['id']?.toString() == currentUserId) return entry.key;
  }
  return null;
}

bool get _currentUserSeatIsMuted {
  final seatNumber = _currentUserSeatNumber;
  return seatNumber != null && mutedSeatNumbers.contains(seatNumber);
}

  void _closeRoomChatInput() {
    if (!_roomChatOpen) return;
    _roomChatMetricsDebounce?.cancel();
    _roomChatKeyboardWasVisible = false;
    FocusManager.instance.primaryFocus?.unfocus();
    if (mounted) setState(() { _roomChatOpen = false; _roomCustomEmojiOpen = false; });
  }

  // The MINDO keyboard is an in-app Flutter panel. Native keyboard insets are
  // intentionally ignored so Android/iOS IME animations cannot split the UI.
  @override
  void didChangeMetrics() {}

  void _openRoomChat() {
    _roomChatMetricsDebounce?.cancel();
    _roomChatKeyboardWasVisible = false;
    if (mounted) setState(() { _roomChatOpen = true; _roomCustomEmojiOpen = false; });
  }

void _roomMessage(String message) {
  if (!mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text(message)),
  );
}

Future<void> _openMiniProfile(Map<String, dynamic> member, {int? seatNumber}) async {
  final targetId = (member['id'] ?? member['user_id'] ?? '').toString();
  if (targetId.isEmpty) return;
  final isSelf = currentUserId != null && targetId == currentUserId;
  final role = (member['room_role'] ?? member['role'] ?? 'member').toString().toLowerCase();
  final memberPublicUid = (member['public_uid'] ?? member['user_public_uid'] ?? '').toString();
  final isTargetOwner = role == 'owner' || (widget.ownerPublicUid.isNotEmpty && memberPublicUid == widget.ownerPublicUid);
  final isTargetAdmin = role == 'moderator' || role == 'admin';
  final int? resolvedSeatNumber = seatNumber ?? (() {
    for (final entry in seatMembers.entries) {
      if (entry.value['id']?.toString() == targetId) return entry.key;
    }
    final parsed = int.tryParse('${member['seat_number'] ?? ''}');
    return parsed;
  })();
  final canManage = _isRoomOwner || _isRoomModerator;
  final canManageAdmin = _isRoomOwner && !isTargetOwner && !isSelf;
  bool following = false;
  bool followLoaded = false;
  try {
    final status = await api.getFollowStatus(widget.token, targetId);
    following = status['following'] == true;
    followLoaded = true;
  } catch (_) { followLoaded = true; }
  if (!mounted) return;
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    isDismissible: true,
    enableDrag: true,
    backgroundColor: Colors.transparent,
    barrierColor: Colors.black.withOpacity(.68),
    builder: (sheetContext) => StatefulBuilder(builder: (sheetContext, refresh) {
      final name = (member['display_name'] ?? member['username'] ?? 'MINDO User').toString();
      final avatar = (member['avatar_url'] ?? '').toString();
      final agencyName = (member['agency_name'] ?? member['agency']?['name'] ?? '').toString().trim();
      final agencyId = (member['agency_id'] ?? member['agency']?['public_uid'] ?? member['agency']?['id'] ?? '').toString();
      final agencyFlag = (member['agency_country_flag'] ?? member['agency_flag'] ?? member['agency']?['flag'] ?? '').toString();
      final agencyDp = (member['agency_avatar_url'] ?? member['agency_dp'] ?? member['agency']?['avatar_url'] ?? '').toString();
      final hasAgency = agencyName.isNotEmpty && agencyName.toLowerCase() != 'no agency';
      final activeSeatNumber = resolvedSeatNumber;
      final seated = activeSeatNumber != null;
      final seatMuted = seated && mutedSeatNumbers.contains(activeSeatNumber);
      const gold = Color(0xFFFFD45E);
      const pink = Color(0xFFFF48C8);
      const purple = Color(0xFF9D43FF);
      const cyan = Color(0xFF20C9FF);
      const green = Color(0xFF36E85C);
      const red = Color(0xFFFF354F);

      Widget neonAction(IconData icon, String tooltip, VoidCallback onTap, Color color, {bool showPlus = false}) =>
        Container(
          width: 62, height: 62,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(center: const Alignment(-.35, -.45), radius: 1.05,
              colors: [Color.lerp(color, Colors.white, .38)!, color.withOpacity(.92), const Color(0xFF07162F)]),
            border: Border.all(color: Color.lerp(color, Colors.white, .35)!, width: 2.2),
            boxShadow: [BoxShadow(color: color.withOpacity(.72), blurRadius: 18, spreadRadius: 2),
              BoxShadow(color: color.withOpacity(.28), blurRadius: 30, spreadRadius: 5)],
          ),
          child: Stack(alignment: Alignment.center, children: [
            Positioned(top: 7, left: 12, right: 12, child: Container(height: 8,
              decoration: BoxDecoration(borderRadius: BorderRadius.circular(20),
                gradient: LinearGradient(colors: [Colors.white.withOpacity(.42), Colors.white.withOpacity(0)])))),
            IconButton(tooltip: tooltip, onPressed: onTap,
              icon: Icon(icon, color: Colors.white, size: 29)),
            if (showPlus) const Positioned(right: 7, top: 5,
              child: Icon(Icons.add_rounded, color: Colors.white, size: 17)),
          ]),
        );

      Widget roleBadge() => Container(
        width: 56, height: 56,
        decoration: BoxDecoration(shape: BoxShape.circle,
          gradient: const LinearGradient(colors: [Color(0xFF4B267D), Color(0xFF160B31)]),
          border: Border.all(color: gold, width: 1.8),
          boxShadow: const [BoxShadow(color: Color(0x99FFC857), blurRadius: 12)]),
        child: const Icon(Icons.person_rounded,
          color: gold, size: 31),
      );

      Widget bottomControl(IconData icon, String tooltip, VoidCallback onTap, Color color, {IconData? overlay}) =>
        Container(
          width: 68, height: 68,
          decoration: BoxDecoration(shape: BoxShape.circle,
            gradient: RadialGradient(center: const Alignment(-.3, -.4), radius: 1.1,
              colors: [Color.lerp(color, Colors.white, .32)!, color.withOpacity(.88), const Color(0xFF06172C)]),
            border: Border.all(color: Color.lerp(color, Colors.white, .35)!, width: 2.2),
            boxShadow: [BoxShadow(color: color.withOpacity(.72), blurRadius: 17, spreadRadius: 2)]),
          child: Stack(alignment: Alignment.center, children: [
            IconButton(tooltip: tooltip, onPressed: onTap,
              icon: Stack(alignment: Alignment.center, children: [
                Icon(icon, color: Colors.white, size: 29),
                if (overlay != null) Positioned(right: -5, top: -5,
                  child: Icon(overlay, color: Colors.white, size: 17)),
              ])),
          ]),
        );


      final screenSize = MediaQuery.of(sheetContext).size;
      final double miniProfileHeight = (screenSize.height * 0.46).clamp(360.0, 500.0).toDouble();
      return SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.bottomCenter,
          child: Container(
            width: double.infinity,
            height: miniProfileHeight,
            margin: const EdgeInsets.fromLTRB(4, 0, 4, 4),
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(34),
              border: Border.all(color: gold, width: 2.2),
              gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight,
                colors: [Color(0xFF09051F), Color(0xFF32105F), Color(0xFF062A72),
                  Color(0xFF170A4C), Color(0xFF071B48), Color(0xFF3A0750), Color(0xFF09051F)],
                stops: [0, .18, .36, .52, .70, .86, 1]),
              boxShadow: const [BoxShadow(color: Color(0xAAFFB52E), blurRadius: 20, spreadRadius: 1),
                BoxShadow(color: Color(0xAA8C20FF), blurRadius: 30, spreadRadius: 2)],
            ),
            child: Stack(children: [
              Positioned.fill(child: CustomPaint(painter: _MindoMiniProfileDiamondPainter())),
              Positioned(top: 0, left: 0, right: 0, child: Container(height: 5,
                decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFFFFE9A0), Color(0xFFFFB52E), Color(0xFFFF55D7)])))),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(children: [
                  Container(width: 48, height: 5, decoration: BoxDecoration(color: Colors.white54, borderRadius: BorderRadius.circular(8))),
                  const SizedBox(height: 8),
                  GestureDetector(
                    onTap: () { Navigator.pop(sheetContext); _openPublicProfile(member); },
                    child: Container(padding: const EdgeInsets.all(5), decoration: BoxDecoration(shape: BoxShape.circle,
                      border: Border.all(color: gold, width: 3),
                      boxShadow: const [BoxShadow(color: Color(0xCCFFB52E), blurRadius: 18, spreadRadius: 2)]),
                      child: CircleAvatar(radius: 38, backgroundColor: const Color(0xFF30204E),
                        backgroundImage: avatar.startsWith('http') ? NetworkImage(avatar) : null,
                        child: avatar.startsWith('http') ? null : const Icon(Icons.person, color: Colors.white, size: 46))),
                  ),
                  const SizedBox(height: 5),
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w900, shadows: [Shadow(color: Color(0xFFFFC34D), blurRadius: 8)]))),
                  ]),
                  const SizedBox(height: 3),
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Text('ID: ${member['public_uid'] ?? member['id'] ?? '--'}',
                      style: const TextStyle(color: Color(0xFF56DFFF), fontSize: 13, fontWeight: FontWeight.w900,
                        shadows: [Shadow(color: Color(0xFF1D8CFF), blurRadius: 7)])),
                    IconButton(
                      tooltip: 'Copy UID',
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.all(2),
                      constraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: (member['public_uid'] ?? member['id'] ?? '').toString()));
                        _roomMessage('UID copied');
                      },
                      icon: const Icon(Icons.copy_rounded, color: Color(0xFFFFD45E), size: 16),
                    ),
                    const SizedBox(width: 4),
                    Icon(
                      (['female', 'woman', 'f'].contains((member['gender'] ?? '').toString().trim().toLowerCase()))
                          ? Icons.female_rounded
                          : Icons.male_rounded,
                      color: (['female', 'woman', 'f'].contains((member['gender'] ?? '').toString().trim().toLowerCase()))
                          ? const Color(0xFFFF72C8) : const Color(0xFF52C7FF),
                      size: 17,
                    ),
                  ]),
                  const SizedBox(height: 5),
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Text(
                      (member['country_flag'] ?? member['flag'] ?? member['country_emoji'] ?? '🌐').toString(),
                      style: const TextStyle(fontSize: 17),
                    ),
                    const SizedBox(width: 9),
                    if ((member['wealth_level_icon_url'] ?? '').toString().isNotEmpty)
                      Image.network(member['wealth_level_icon_url'].toString(), width: 17, height: 17, errorBuilder: (_, __, ___) => const Icon(Icons.diamond, color: Color(0xFFFFC45C), size: 16))
                    else
                      const Icon(Icons.diamond_rounded, color: Color(0xFFFFC45C), size: 16),
                    const SizedBox(width: 3),
                    Text('W ${member['wealth_level'] ?? member['level'] ?? 1}',
                      style: const TextStyle(color: Color(0xFFFFD36C), fontSize: 12, fontWeight: FontWeight.w800)),
                    const SizedBox(width: 10),
                    if ((member['charm_level_icon_url'] ?? '').toString().isNotEmpty)
                      Image.network(member['charm_level_icon_url'].toString(), width: 17, height: 17, errorBuilder: (_, __, ___) => const Icon(Icons.favorite_rounded, color: Color(0xFFFF72B7), size: 16))
                    else
                      const Icon(Icons.favorite_rounded, color: Color(0xFFFF72B7), size: 16),
                    const SizedBox(width: 3),
                    Text('C ${member['charm_level'] ?? 1}',
                      style: const TextStyle(color: Color(0xFFFF9ACD), fontSize: 12, fontWeight: FontWeight.w800)),
                  ]),
                  const SizedBox(height: 6),
                  if (hasAgency) Container(
                    width: double.infinity, height: 52, padding: const EdgeInsets.symmetric(horizontal: 8),
                    decoration: BoxDecoration(borderRadius: BorderRadius.circular(22),
                      gradient: const LinearGradient(colors: [Color(0xFF100B32), Color(0xFF30084A)]),
                      border: Border.all(color: pink, width: 1.7),
                      boxShadow: const [BoxShadow(color: Color(0x887F25FF), blurRadius: 12)]),
                    child: Row(children: [
                      CircleAvatar(radius: 21, backgroundColor: const Color(0xFF25114C),
                        backgroundImage: agencyDp.startsWith('http') ? NetworkImage(agencyDp) : null,
                        child: agencyDp.startsWith('http') ? null : const Icon(Icons.shield, color: gold, size: 25)),
                      const SizedBox(width: 10),
                      Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(agencyName, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 14)),
                        const SizedBox(height: 3),
                        Text('${agencyFlag.isEmpty ? '🌐' : agencyFlag}  |  ID: ${agencyId.isEmpty ? '--' : agencyId}',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Color(0xFFE9D9FF), fontSize: 12, fontWeight: FontWeight.w600)),
                      ])),
                    ]),
                  ),
                  if (hasAgency) const SizedBox(height: 8),
                  const Spacer(),
                  if (!isSelf) Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                    neonAction(Icons.thumb_up_rounded,
                      following ? 'Unfollow' : 'Follow', () async {
                        try { final result = await api.toggleFollow(widget.token, targetId); refresh(() => following = result['following'] == true); }
                        catch (e) { _roomMessage(e.toString().replaceFirst('Exception: ', '')); }
                      }, const Color(0xFF087DFF), showPlus: !following),
                    neonAction(Icons.alternate_email_rounded, 'Mention', () {
                      Navigator.pop(sheetContext); _openRoomChat();
                      _roomMessage('Mention @${member['display_name'] ?? name}');
                    }, const Color(0xFFFF28C8)),
                    neonAction(Icons.chat_bubble_rounded, 'Private chat', () {
                      Navigator.pop(sheetContext);
                      Navigator.push(context, MaterialPageRoute(builder: (_) => PrivateChatScreen(token: widget.token,
                        userId: targetId, userName: name, avatarUrl: avatar)));
                    }, const Color(0xFF12BFFF)),
                    neonAction(Icons.card_giftcard_rounded, 'Send gift', () {
                      Navigator.pop(sheetContext); _openRoomGiftSheet();
                    }, const Color(0xFFFFA51F)),
                  ]),
                  const SizedBox(height: 8),
                  Container(height: 1.5, decoration: BoxDecoration(gradient: const LinearGradient(colors: [Colors.transparent, Color(0xFFDA62FF), gold, Colors.transparent]),
                    boxShadow: const [BoxShadow(color: Color(0xAA9B35FF), blurRadius: 8)])),
                  const SizedBox(height: 10),
                  Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: [
                    if (isSelf && seated)
                      bottomControl(Icons.mic, 'Leave seat', () async {
                        Navigator.pop(sheetContext);
                        await _runRoomAction('remove_from_seat', seatNumber: activeSeatNumber, targetUserId: targetId);
                      }, green, overlay: Icons.arrow_downward_rounded),
                    if (!isSelf && canManage)
                      bottomControl(Icons.mic, seated ? 'Remove from seat' : 'Invite to seat', () async {
                        Navigator.pop(sheetContext);
                        if (seated) {
                          await _runRoomAction('remove_from_seat', seatNumber: activeSeatNumber, targetUserId: targetId);
                        } else {
                          _roomMessage('Select an available seat to invite this user.');
                        }
                      }, green, overlay: seated ? Icons.arrow_downward_rounded : Icons.arrow_upward_rounded),
                    if (canManageAdmin)
                      bottomControl(isTargetAdmin ? Icons.person_rounded : Icons.person_add_alt_1_rounded,
                        isTargetAdmin ? 'Remove admin' : 'Assign admin', () async {
                          Navigator.pop(sheetContext);
                          await _runRoomAction(isTargetAdmin ? 'remove_admin' : 'set_admin',
                            seatNumber: activeSeatNumber, targetUserId: targetId);
                        }, purple, overlay: isTargetAdmin ? null : Icons.add_rounded),
                    if (!isSelf && canManage && seated)
                      bottomControl(seatMuted ? Icons.mic_off_rounded : Icons.mic_rounded,
                        seatMuted ? 'Unmute microphone' : 'Mute microphone', () async {
                          Navigator.pop(sheetContext);
                          await _runRoomAction(seatMuted ? 'unmute_mic' : 'mute_mic',
                            seatNumber: activeSeatNumber, targetUserId: targetId);
                        }, purple),
                    if (_isRoomOwner && !isSelf && !isTargetOwner)
                      bottomControl(Icons.logout_rounded, 'Kick out', () async {
                        Navigator.pop(sheetContext);
                        await _runRoomAction('kick_user', seatNumber: activeSeatNumber, targetUserId: targetId);
                      }, red),
                  ]),
                  if (!followLoaded) const Padding(padding: EdgeInsets.only(top: 7), child: SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 1.5, color: gold))),
                  ]),
                ),
            ]),
          ),
        ),
      );
    }),
  );
}


Future<void> _openPublicProfile(Map<String, dynamic> member) async {
  final publicId = (member['id'] ?? '').toString();
  if (publicId.isEmpty) return;
  try {
    final profileResult = await api.getPublicProfile(publicId);
    final profile = Map<String, dynamic>.from(
      profileResult['user'] ?? profileResult,
    );
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PublicProfileScreen(
          user: profile,
          token: widget.token,
        ),
      ),
    );
  } catch (e) {
    _roomMessage(e.toString().replaceFirst('Exception: ', ''));
  }
}

Future<void> _leaveSeat(int seatNumber) async {
  try {
    await api.leaveRoomSeat(widget.token, widget.roomId, seatNumber);
    await loadRoomMembers();
  } catch (e) {
    _roomMessage(e.toString().replaceFirst('Exception: ', ''));
  }
}

Future<void> _runRoomAction(
  String action, {
  int? seatNumber,
  String? targetUserId,
}) async {
  try {
    await api.roomModerationAction(
      widget.token,
      widget.roomId,
      {
        'action': action,
        if (seatNumber != null) 'seatNumber': seatNumber,
        if (targetUserId != null) 'targetUserId': targetUserId,
      },
    );
    await loadRoomMembers();
  } catch (e) {
    // Mute/unmute is intentionally silent: do not show the generic
    // "Action completed" style notification for these two seat actions.
    // Refresh the server-authoritative seat state even if LiveKit moderation
    // reports an error, and keep the failure in the debug log.
    if (action == 'mute_mic' || action == 'unmute_mic') {
      await loadRoomMembers();
      debugPrint('Seat $action failed: $e');
      return;
    }
    _roomMessage(e.toString().replaceFirst('Exception: ', ''));
  }
}

void _showSeatActionSheet({
  required int seatNumber,
  required Map<String, dynamic>? member,
}) {
  final isBlocked = blockedSeatNumbers.contains(seatNumber);
  final isOccupied = member != null;
  final isOwnSeat = isOccupied &&
      currentUserId != null &&
      member?['id']?.toString() == currentUserId;

  final actions = <Map<String, dynamic>>[];

  if (isBlocked) {
    if (_canModerate) {
      actions.add({'label': 'Unblock Seat', 'icon': Icons.lock_open_rounded, 'action': 'unblock_seat'});
    } else {
      _roomMessage('This seat is locked.');
      return;
    }
  } else if (!isOccupied) {
    if (_canModerate) {
      actions.addAll([
        {'label': 'Join Seat', 'icon': Icons.event_seat_rounded, 'action': 'join_seat'},
        {'label': 'Invite him/her to take mic', 'icon': Icons.record_voice_over_rounded, 'action': 'invite_to_mic'},
        {'label': mutedSeatNumbers.contains(seatNumber) ? 'Unmute Mic' : 'Mute Mic', 'icon': mutedSeatNumbers.contains(seatNumber) ? Icons.mic_rounded : Icons.mic_off_rounded, 'action': mutedSeatNumbers.contains(seatNumber) ? 'unmute_mic' : 'mute_mic'},
        {'label': 'Block Seat', 'icon': Icons.lock_rounded, 'action': 'block_seat'},
      ]);
    } else {
      _joinEmptySeat(seatNumber);
      return;
    }
  } else if (isOwnSeat) {
    _openOwnSeatSheet(seatNumber, member!);
    return;
  } else if (_canModerate) {
    if (_isRoomOwner) {
      actions.add({'label': 'Set Admin', 'icon': Icons.workspace_premium_rounded, 'action': 'set_admin'});
    }
    actions.addAll([
      {'label': 'Kick Out User', 'icon': Icons.logout_rounded, 'action': 'kick_user'},
      {'label': mutedSeatNumbers.contains(seatNumber) ? 'Unmute Mic' : 'Mute Mic', 'icon': mutedSeatNumbers.contains(seatNumber) ? Icons.mic_rounded : Icons.mic_off_rounded, 'action': mutedSeatNumbers.contains(seatNumber) ? 'unmute_mic' : 'mute_mic'},
      {'label': 'Remove from Seat', 'icon': Icons.event_seat_rounded, 'action': 'remove_from_seat'},
    ]);
  } else {
    _openPublicProfile(member!);
    return;
  }

  showModalBottomSheet(
    context: context,
    backgroundColor: const Color(0xFF171225),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 14, 18, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 44, height: 5,
              decoration: BoxDecoration(
                color: Colors.white30,
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              isOccupied
                  ? (member?['display_name'] ?? member?['username'] ?? 'Room User').toString()
                  : 'Seat $seatNumber',
              style: const TextStyle(
                color: Color(0xFFFFD36A),
                fontSize: 17,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 8),
            ...actions.map((item) => ListTile(
              leading: Icon(item['icon'] as IconData, color: const Color(0xFFFFD36A)),
              title: Text(
                item['label'] as String,
                style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
              ),
              onTap: () {
                Navigator.pop(sheetContext);
                final action = item['action'] as String;
                if (action == 'invite_to_mic') {
                  _roomMessage('Mic invitations need the room notification flow; not connected yet.');
                  return;
                }
                if (action == 'join_seat') {
                  _joinEmptySeat(seatNumber);
                  return;
                }
                _runRoomAction(
                  action,
                  seatNumber: seatNumber,
                  targetUserId: member?['id']?.toString(),
                );
              },
            )),
          ],
        ),
      ),
    ),
  );
}

void _openOwnSeatSheet(int seatNumber, Map<String, dynamic> member) {
  showModalBottomSheet(
    context: context,
    backgroundColor: const Color(0xFF171225),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
    ),
    builder: (sheetContext) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ListTile(
            leading: const Icon(Icons.person_rounded, color: Color(0xFFFFD36A)),
            title: const Text('My Room Profile', style: TextStyle(color: Colors.white)),
            onTap: () {
              Navigator.pop(sheetContext);
              _openPublicProfile(member);
            },
          ),
          ListTile(
            leading: const Icon(Icons.event_seat_rounded, color: Colors.redAccent),
            title: const Text('Leave Seat', style: TextStyle(color: Colors.redAccent)),
            onTap: () {
              Navigator.pop(sheetContext);
              _leaveSeat(seatNumber);
            },
          ),
        ],
      ),
    ),
  );
}

Future<void> _joinEmptySeat(int seatNumber) async {
  try {
    final result = await api.joinRoomSeat(widget.token, widget.roomId, seatNumber);
    await loadRoomMembers();
  } catch (e) {
    _roomMessage(e.toString().replaceFirst('Exception: ', ''));
  }
}

Future<void> loadRoomMembers() async {
  try {
    final result = await api.getRoomMembers(
      widget.token,
      widget.roomId,
    );

    final List<dynamic> seats = result['seats'] ?? [];
    final int updatedRoomMemberCount = int.tryParse('${result['memberCount'] ?? result['member_count'] ?? 0}') ?? 0;
    final int updatedRoomListenerCount = int.tryParse('${result['listenerCount'] ?? result['listener_count'] ?? 0}') ?? 0;
    final int updatedRoomOccupiedCount = int.tryParse('${result['occupiedMemberCount'] ?? result['occupied_member_count'] ?? 0}') ?? 0;
    final currentUser = result['currentUser'] ?? result['current_user'];
    if (currentUser is Map) {
      currentRoomRole = (currentUser['role'] ?? 'member').toString().toLowerCase();
      currentUserId = currentUser['id']?.toString();
      currentRoomUser = Map<String, dynamic>.from(currentUser);
    }
    final Set<int> updatedBlocked = <int>{};
    final Set<int> updatedMuted = <int>{};
    for (final seat in seats) {
      if (seat['isMuted'] == true || seat['is_muted'] == true) {
        updatedMuted.add(int.parse(seat['seatNumber'].toString()));
      }
    }
    for (final seat in seats) {
      if (seat['isBlocked'] == true) {
        updatedBlocked.add(int.parse(seat['seatNumber'].toString()));
      }
    }
    final Map<int, Map<String, dynamic>> updated = {};

    for (final seat in seats) {
      final user = seat['user'];
      if (user != null) {
        updated[int.parse(seat['seatNumber'].toString())] =
            Map<String, dynamic>.from(user);
      }
    }

    if (mounted) {
      setState(() {
        seatMembers
          ..clear()
          ..addAll(updated);
        blockedSeatNumbers
          ..clear()
          ..addAll(updatedBlocked);
        mutedSeatNumbers
          ..clear()
          ..addAll(updatedMuted);
        roomMemberCount = updatedRoomMemberCount;
        roomListenerCount = updatedRoomListenerCount;
        roomOccupiedMemberCount = updatedRoomOccupiedCount;
      });
      final hasApprovedSeatNow = _hasApprovedMicSeat && !_currentUserSeatIsMuted;
      if (_currentUserSeatIsMuted) {
        try {
          await _liveKitRoom?.localParticipant?.setMicrophoneEnabled(false);
        } catch (e) {
          debugPrint('Applying muted-seat lock failed: $e');
        }
        if (mounted && microphoneOn) {
          setState(() => microphoneOn = false);
        }
      }
      // Taking a seat must not mute the user's microphone. Preserve the
      // current mic state; only the server publish grant may require reconnect.
      // Keep the server-issued LiveKit publish grant in sync with the actual
      // approved seat. Compare against the current token grant, not only the
      // previous seat state: a seat may be approved while an earlier token
      // connection is still in progress, and that first reconnect can be skipped.
      if (_presenceStarted && hasApprovedSeatNow != _liveKitCanPublish) {
        await _connectLiveKit(forceReconnect: true);
      }
    }
  } catch (e) {
    debugPrint('Load room members error: $e');
  }
}
  @override
  void initState() {
    super.initState();
    _loadSavedRoomTheme();
    // When entering a different room while a minimized room is active,
    // retarget the single floating window to the newly opened room.
    if (_mindoMinimizedRoom.value != null) {
      _mindoMinimizedRoom.value = _MindoMinimizedRoomData(
        widget.coverImageUrl ?? '',
        widget.roomId,
      );
    }
    // Do not carry a previous room's cached seat assignment into this room.
    // loadRoomMembers() immediately repopulates these from the server.
    seatMembers.clear();
    mutedSeatNumbers.clear();
    blockedSeatNumbers.clear();
    currentUserId = null;
    currentRoomUser = null;
    currentRoomRole = 'member';
    roomMemberCount = 0;
    roomListenerCount = 0;
    roomOccupiedMemberCount = 0;
    WidgetsBinding.instance.addObserver(this);
    WakelockPlus.enable();
    _voiceWaveController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 650),
    )..repeat(reverse: true);
    _loadRoomFollowStatus();
    _loadRoomSystemNotice();
    _roomSystemNoticePoll = Timer.periodic(const Duration(seconds: 10), (_) => _loadRoomSystemNotice());
    _loadRoomTotalCoins();
    // Refresh the server-authoritative daily room total for every room member.
    // Saudi-local midnight is calculated by the server, not the device clock.
    _roomCoinPoll = Timer.periodic(
      const Duration(seconds: 2),
      (_) => _loadRoomTotalCoins(),
    );
  loadRoomMembers();
  _startPresence();
  _loadRoomEmojis();
  _pollRoomReactions();
  _reactionPoll = Timer.periodic(const Duration(seconds: 2), (_) => _pollRoomReactions());
  _pollRoomGiftEvents();
  _giftPoll = Timer.periodic(const Duration(seconds: 2), (_) => _pollRoomGiftEvents());
  _seatPoll = Timer.periodic(const Duration(seconds: 2), (_) => loadRoomMembers());
}

  Future<void> _pollRoomEntryEvents() async {
    if (_entryPollInFlight || !mounted) return;
    _entryPollInFlight = true;
    try {
      final sinceMillis = _roomEntrySessionSinceMillis;
      if (sinceMillis == null) return;
      final sessionEntryId = _roomEntrySessionEventId;
      if (sessionEntryId == null || sessionEntryId.isEmpty) return;
      final result = await api.getRoomEntryEvents(widget.token, widget.roomId, sinceMillis, sessionEntryId);
      final rawEvents = result['events'];
      if (rawEvents is! List) return;
      final fresh = <Map<String, dynamic>>[];
      for (final raw in rawEvents) {
        if (raw is! Map) continue;
        final event = Map<String, dynamic>.from(raw);
        final id = (event['id'] ?? '').toString();
        if (id.isEmpty || !_seenRoomEntryIds.add(id)) continue;
        fresh.add(event);
      }
      if (fresh.isEmpty || !mounted) return;
      // The API returns events in ascending event_seq order. Queue them in that
      // order and reveal one at a time, instead of inserting a whole poll batch
      // in a single frame (which made several entries appear together).
      _pendingRoomEntryEvents.addAll(fresh);
      _drainRoomEntryQueue();
    } catch (e) {
      debugPrint('Room entry notification poll failed: $e');
    } finally {
      _entryPollInFlight = false;
    }
  }

  Future<void> _drainRoomEntryQueue() async {
    if (_entryQueueDraining || !mounted) return;
    _entryQueueDraining = true;
    try {
      while (_pendingRoomEntryEvents.isNotEmpty && mounted) {
        final event = _pendingRoomEntryEvents.removeAt(0);
        setState(() {
          _roomEntryFeed.add(event);
          if (_roomEntryFeed.length > 100) {
            _roomEntryFeed.removeRange(0, _roomEntryFeed.length - 100);
          }
        });
        // Do not scroll the chat when an entry arrives. Entry banners are
        // rendered in a separate fixed region above the message ListView.
        // Give each banner its own visible slide-in before starting the next.
        await Future.delayed(const Duration(milliseconds: 520));
      }
    } finally {
      _entryQueueDraining = false;
      if (_pendingRoomEntryEvents.isNotEmpty && mounted) {
        _drainRoomEntryQueue();
      }
    }
  }

  Future<void> _pollRoomGiftEvents() async {
    try {
      final result = await api.getRoomGiftEvents(widget.token, widget.roomId);
      final rawEvents = result['events'];
      if (rawEvents is! List) return;
      final fresh = <Map<String, dynamic>>[];
      for (final raw in rawEvents) {
        if (raw is! Map) continue;
        final event = Map<String, dynamic>.from(raw);
        final id = '${event['id'] ?? ''}';
        if (id.isEmpty || _seenGiftEventIds.contains(id)) continue;
        _seenGiftEventIds.add(id);
        fresh.add(event);
      }
      // Seed recent events on room entry; do not replay gifts sent before joining.
      if (!_giftEventsInitialized) {
        _giftEventsInitialized = true;
        if (mounted && rawEvents.isNotEmpty) {
          final history = rawEvents.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();
          setState(() {
            _roomGiftFeed
              ..clear()
              ..addAll(history.take(100));
          });
        }
        while (_seenGiftEventIds.length > 300) {
          _seenGiftEventIds.remove(_seenGiftEventIds.first);
        }
        return;
      }
      if (fresh.isEmpty || !mounted) return;
      setState(() {
        _roomGiftFeed.insertAll(0, fresh);
        if (_roomGiftFeed.length > 100) _roomGiftFeed.removeRange(100, _roomGiftFeed.length);
      });
      // Events arrive newest-first; queue them chronologically so every
      // selected recipient receives an individual room notification.
      _giftEventQueue.addAll(fresh.reversed);
      _showNextRoomGiftEvent();
      while (_seenGiftEventIds.length > 300) {
        _seenGiftEventIds.remove(_seenGiftEventIds.first);
      }
    } catch (e) {
      debugPrint('Room gift event polling failed: $e');
    }
  }


  Future<void> _playRoomGiftSound(Map<String, dynamic> event) async {
    final url = '${event['mp3_url'] ?? ''}'.trim();
    if (!url.startsWith('https://')) return;
    try {
      await _giftAudioPlayer.stop();
      await _giftAudioPlayer.play(UrlSource(url));
    } catch (e) {
      debugPrint('Room gift sound failed: $e');
    }
  }

  void _showNextRoomGiftEvent() {
    if (!mounted || _giftEventQueue.isEmpty) return;
    final event = _giftEventQueue.removeAt(0);
    _giftOverlayTimer?.cancel();
    setState(() => _activeGiftEvent = event);
    _playRoomGiftSound(event);
    _giftOverlayTimer = Timer(const Duration(seconds: 15), () {
      if (!mounted) return;
      setState(() => _activeGiftEvent = null);
      if (_giftEventQueue.isNotEmpty) _showNextRoomGiftEvent();
    });
  }

  Future<void> _loadRoomEmojis() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList('mindo_room_emojis_${widget.roomId}');
    if (saved != null && mounted) setState(() => _roomEmojis = saved);
  }

  Future<void> _saveRoomEmojis() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList('mindo_room_emojis_${widget.roomId}', _roomEmojis);
  }

  Future<void> _pollRoomReactions() async {
    try {
      final result = await api.getRoomReactions(widget.token, widget.roomId, _lastReactionId);
      final events = result['reactions'];
      if (events is! List) return;
      for (final event in events) {
        if (event is! Map) continue;
        final id = int.tryParse('${event['id']}') ?? 0;
        if (id > _lastReactionId) _lastReactionId = id;
        final userId = event['user_id']?.toString() ?? '';
        final emoji = event['emoji']?.toString() ?? '';
        if (userId.isEmpty || emoji.isEmpty || !mounted) continue;
        _reactionTimers[userId]?.cancel();
        setState(() => _activeReactions[userId] = emoji);
        _reactionTimers[userId] = Timer(const Duration(seconds: 3), () {
          if (mounted) setState(() => _activeReactions.remove(userId));
          _reactionTimers.remove(userId);
        });
      }
    } catch (e) { debugPrint('Room reaction polling failed: $e'); }
  }

  Future<void> _sendRoomReaction(String emoji) async {
    try {
      await api.sendRoomReaction(widget.token, widget.roomId, emoji);
      await _pollRoomReactions();
    } catch (e) { _roomMessage(e.toString().replaceFirst('Exception: ', '')); }
  }

  void _openEmojiPicker() {
    showModalBottomSheet(context: context, backgroundColor: const Color(0xFF171225),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheetContext) => StatefulBuilder(builder: (context, refreshSheet) => SafeArea(
        child: Padding(padding: const EdgeInsets.all(18), child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [const Expanded(child: Text('Room Reactions', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold))),
            TextButton.icon(onPressed: () { Navigator.pop(sheetContext); _manageRoomEmojis(); }, icon: const Icon(Icons.edit, color: Color(0xFFFFD36A)), label: const Text('Manage', style: TextStyle(color: Color(0xFFFFD36A))))]),
          const SizedBox(height: 10),
          GridView.builder(shrinkWrap: true, physics: const NeverScrollableScrollPhysics(), itemCount: _roomEmojis.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 5, mainAxisSpacing: 10, crossAxisSpacing: 10),
            itemBuilder: (_, index) => InkWell(onTap: () { final e = _roomEmojis[index]; Navigator.pop(sheetContext); _sendRoomReaction(e); }, child: Center(child: Text(_roomEmojis[index], style: const TextStyle(fontSize: 30))))),
        ])))));
  }

  void _manageRoomEmojis() {
    final controller = TextEditingController();
    showModalBottomSheet(context: context, backgroundColor: const Color(0xFF171225), isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheetContext) => StatefulBuilder(builder: (context, refreshSheet) => Padding(
        padding: EdgeInsets.fromLTRB(18, 18, 18, MediaQuery.of(context).viewInsets.bottom + 18),
        child: SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Manage My Emojis', style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)),
          const SizedBox(height: 12),
          Row(children: [Expanded(child: TextField(controller: controller, style: const TextStyle(color: Colors.white), decoration: const InputDecoration(hintText: 'Add one emoji', hintStyle: TextStyle(color: Colors.white54)))),
            IconButton(onPressed: () { final value = controller.text.trim(); if (value.isNotEmpty && !_roomEmojis.contains(value)) { setState(() => _roomEmojis.add(value)); refreshSheet(() {}); controller.clear(); _saveRoomEmojis(); } }, icon: const Icon(Icons.add_circle, color: Color(0xFFFFD36A), size: 30))]),
          const SizedBox(height: 10),
          ConstrainedBox(constraints: const BoxConstraints(maxHeight: 260), child: GridView.builder(shrinkWrap: true, itemCount: _roomEmojis.length,
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 5),
            itemBuilder: (_, index) => Stack(alignment: Alignment.topRight, children: [Center(child: Text(_roomEmojis[index], style: const TextStyle(fontSize: 27))),
              GestureDetector(onTap: () { setState(() => _roomEmojis.removeAt(index)); refreshSheet(() {}); _saveRoomEmojis(); }, child: const Icon(Icons.cancel, color: Colors.redAccent, size: 17))]))),
          const SizedBox(height: 8), Text('No emoji limit • Saved on this device', style: TextStyle(color: Colors.white60, fontSize: 12)),
        ])))));
  }

  Future<void> _showSeatRequests() async {
    if (currentRoomRole != 'owner' && currentRoomRole != 'moderator') {
      final freeSeat = List<int>.generate(widget.seatCount, (i) => i + 1).firstWhere((n) => !seatMembers.containsKey(n), orElse: () => 0);
      if (freeSeat == 0) { _roomMessage('No available seat right now.'); return; }
      try { await api.createSeatRequest(widget.token, widget.roomId, freeSeat); _roomMessage('Seat request sent to room owner/moderator.'); }
      catch (e) { _roomMessage(e.toString().replaceFirst('Exception: ', '')); }
      return;
    }
    setState(() => _loadingSeatRequests = true);
    try {
      final result = await api.getSeatRequests(widget.token, widget.roomId);
      final requests = (result['requests'] as List? ?? []).whereType<Map>().map((e) => Map<String,dynamic>.from(e)).toList();
      if (!mounted) return;
      showDialog(context: context, builder: (dialogContext) => StatefulBuilder(builder: (context, refreshDialog) => AlertDialog(
        backgroundColor: const Color(0xFF171225), title: const Text('Seat Apply Requests', style: TextStyle(color: Colors.white)),
        content: requests.isEmpty ? const Text('No pending seat requests.', style: TextStyle(color: Colors.white70)) : SizedBox(width: double.maxFinite, child: ListView(shrinkWrap: true, children: requests.map((r) => ListTile(
          title: Text(r['display_name']?.toString() ?? r['username']?.toString() ?? 'User', style: const TextStyle(color: Colors.white)),
          subtitle: Text('Seat ${r['seat_number']}', style: const TextStyle(color: Colors.white60)),
          trailing: Wrap(children: [IconButton(icon: const Icon(Icons.check, color: Colors.greenAccent), onPressed: () async { try { await api.decideSeatRequest(widget.token, widget.roomId, '${r['id']}', true); requests.remove(r); await loadRoomMembers(); refreshDialog(() {}); } catch (e) { _roomMessage(e.toString()); } }), IconButton(icon: const Icon(Icons.close, color: Colors.redAccent), onPressed: () async { try { await api.decideSeatRequest(widget.token, widget.roomId, '${r['id']}', false); requests.remove(r); refreshDialog(() {}); } catch (e) { _roomMessage(e.toString()); } })]),
        )).toList())), actions: [TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Close'))])));
    } catch (e) { _roomMessage(e.toString().replaceFirst('Exception: ', '')); }
    finally { if (mounted) setState(() => _loadingSeatRequests = false); }
  }

  Widget _roomLevelBadge(String prefix, dynamic rawLevel, {String? iconUrl}) {
    final level = rawLevel is num ? rawLevel.toInt() : int.tryParse('$rawLevel') ?? 1;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: const Color(0xFF4B176B),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: const Color(0xFFFFD36A), width: .6),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (iconUrl != null && iconUrl.isNotEmpty)
          ClipOval(child: Image.network(iconUrl, width: 11, height: 11, fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => const Icon(Icons.workspace_premium, size: 10, color: Color(0xFFFFD36A))))
        else
          const Icon(Icons.workspace_premium, size: 10, color: Color(0xFFFFD36A)),
        const SizedBox(width: 2),
        Text('$prefix$level', style: const TextStyle(color: Color(0xFFFFE2A0), fontSize: 8, fontWeight: FontWeight.bold)),
      ]),
    );
  }

  Future<void> _openRoomGiftSheet() async {
    List<dynamic> gifts = [];
    try {
      gifts = await api.getGiftCatalog(widget.token);
    } catch (e) {
      debugPrint('Room gift catalogue load failed: $e');
    }
    if (!mounted) return;

    // Build recipients from the actual occupied seats first. The members API's
    // currentUser object contains only id/role, so relying on currentRoomUser
    // for public_uid hides the sender when they are already seated.
    final occupied = seatMembers.entries
        .map((entry) => <String, dynamic>{...entry.value, '_seat_number': entry.key})
        .toList()
      ..sort((a, b) => (int.tryParse('${a['_seat_number']}') ?? 0)
          .compareTo(int.tryParse('${b['_seat_number']}') ?? 0));
    final recipientMembers = <Map<String, dynamic>>[];
    String recipientUid(Map<String, dynamic> member) =>
        '${member['public_uid'] ?? member['publicUid'] ?? member['uid'] ?? ''}'.trim();

    for (final member in occupied) {
      final uid = recipientUid(member);
      if (uid.isEmpty) continue;
      final isSelf = currentUserId != null && '${member['id']}' == currentUserId;
      if (!recipientMembers.any((m) => recipientUid(m) == uid)) {
        recipientMembers.add({...member, '_is_self': isSelf});
      }
    }
    final own = currentRoomUser;
    if (own != null) {
      final uid = recipientUid(own);
      if (uid.isNotEmpty && !recipientMembers.any((m) => recipientUid(m) == uid)) {
        recipientMembers.insert(0, {...own, '_is_self': true});
      }
    }

    // Categories are sourced from active gifts created in the Admin Dashboard.
    final categories = gifts
        .map((raw) => '${(raw as Map)['category'] ?? ''}'.trim())
        .where((name) => name.isNotEmpty)
        .toSet()
        .toList()
      ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (categories.isEmpty) categories.add('General');
    String selectedCategory = categories.first;
    Map<String, dynamic>? selectedGift;
    final selectedRecipients = <String>{};
    int quantity = 1;
    int myCoins = int.tryParse('${currentRoomUser?['coins'] ?? 0}') ?? 0;
    try {
      final profile = await api.me(widget.token);
      final user = profile['user'] is Map ? profile['user'] : profile;
      myCoins = int.tryParse('${user['coins'] ?? myCoins}') ?? myCoins;
    } catch (e) {
      debugPrint('Gift balance refresh failed: $e');
    }
    if (!mounted) return;

    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF171225),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => StatefulBuilder(builder: (context, refresh) {
        bool categoryMatches(Map<String, dynamic> gift) {
          final raw = '${gift['category'] ?? 'General'}'.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
          final wanted = selectedCategory.toLowerCase().replaceAll(RegExp(r'[^a-z]'), '');
          if (wanted == 'general') return raw == 'general' || raw == 'popular' || raw.isEmpty;
          return raw == wanted;
        }
        final filtered = gifts
            .where((raw) => categoryMatches(Map<String, dynamic>.from(raw as Map)))
            .map((raw) => Map<String, dynamic>.from(raw as Map))
            .toList();
        final selectedCount = selectedRecipients.length;
        final selectedPrice = int.tryParse('${selectedGift?['coin_price'] ?? 0}') ?? 0;
        final total = selectedPrice * quantity * selectedCount;

        Widget recipientChip(Map<String, dynamic> member) {
          final uid = recipientUid(member);
          final self = member['_is_self'] == true;
          final label = self ? 'You' : '${member['display_name'] ?? member['username'] ?? 'User'}';
          final avatar = '${member['avatar_url'] ?? ''}';
          final chosen = selectedRecipients.contains(uid);
          return Padding(
            padding: const EdgeInsets.only(right: 10),
            child: InkWell(
              onTap: () => refresh(() {
                if (chosen) { selectedRecipients.remove(uid); } else { selectedRecipients.add(uid); }
              }),
              child: SizedBox(
                width: 60,
                child: Column(children: [
                  Container(
                    padding: const EdgeInsets.all(2),
                    decoration: BoxDecoration(shape: BoxShape.circle,
                      border: Border.all(color: chosen ? const Color(0xFF8BE044) : const Color(0xFFD7B66D), width: chosen ? 2.5 : 1.2)),
                    child: CircleAvatar(radius: 21, backgroundColor: const Color(0xFF49365F),
                      backgroundImage: avatar.startsWith('https://') ? NetworkImage(avatar) : null,
                      child: avatar.startsWith('https://') ? null : const Icon(Icons.person, color: Colors.white, size: 20)),
                  ),
                  const SizedBox(height: 3),
                  Text(label, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: chosen ? const Color(0xFF9BE85A) : const Color(0xFFF3E8D0), fontSize: 9, fontWeight: FontWeight.w600)),
                ]),
              ),
            ),
          );
        }

        return SafeArea(child: SizedBox(
          height: MediaQuery.of(context).size.height * .56,
          child: Padding(
            padding: EdgeInsets.fromLTRB(12, 10, 12, MediaQuery.of(context).viewInsets.bottom + 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Top recipient strip: Mic All, occupied seats, Profile. No Home All button.
              Row(children: [
                InkWell(onTap: () => refresh(() {
                  if (selectedRecipients.length == recipientMembers.length) { selectedRecipients.clear(); }
                  else { selectedRecipients..clear()..addAll(recipientMembers.map(recipientUid).where((uid) => uid.isNotEmpty)); }
                }), child: Container(padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 8), decoration: BoxDecoration(color: const Color(0xFF332641), borderRadius: BorderRadius.circular(12), border: Border.all(color: const Color(0xFFD7B66D))), child: const Column(children: [Icon(Icons.groups_rounded, color: Color(0xFFF5D58E), size: 19), Text('All', style: TextStyle(color: Colors.white, fontSize: 9))]))),
                const SizedBox(width: 8),
                Expanded(child: SizedBox(height: 62, child: ListView(scrollDirection: Axis.horizontal, children: recipientMembers.map(recipientChip).toList()))),
                IconButton(tooltip: 'Profile', onPressed: () {}, icon: const Icon(Icons.account_circle_outlined, color: Color(0xFFF5D58E), size: 28)),
                IconButton(onPressed: () => Navigator.pop(sheetContext), icon: const Icon(Icons.close, color: Colors.white70)),
              ]),
              const SizedBox(height: 7),
              Row(children: [
                Text('LV ${int.tryParse('${currentRoomUser?['level'] ?? currentRoomUser?['wealth_level'] ?? 1}') ?? 1}', style: const TextStyle(color: Color(0xFFF5D58E), fontSize: 12, fontWeight: FontWeight.w900)),
                const SizedBox(width: 8),
                Expanded(child: ClipRRect(borderRadius: BorderRadius.circular(10), child: LinearProgressIndicator(
                  minHeight: 8,
                  value: ((double.tryParse('${currentRoomUser?['level_progress'] ?? currentRoomUser?['progress'] ?? 0}') ?? 0).clamp(0.0, 1.0)),
                  backgroundColor: const Color(0xFF493650),
                  valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFFE8BE63)),
                ))),
                const SizedBox(width: 8),
                const Text('Details', style: TextStyle(color: Color(0xFFF5D58E), fontSize: 11)),
              ]),
              const SizedBox(height: 9),
              // Fixed category row.
              Row(children: categories.map((c) => Expanded(child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 2),
                child: InkWell(onTap: () => refresh(() { selectedCategory = c; selectedGift = null; }), child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(color: selectedCategory == c ? const Color(0xFF59412D) : const Color(0xFF292137), borderRadius: BorderRadius.circular(10), border: Border.all(color: selectedCategory == c ? const Color(0xFFD7B66D) : Colors.white10)),
                  child: Text(c, textAlign: TextAlign.center, style: TextStyle(color: selectedCategory == c ? const Color(0xFFFFE3A5) : Colors.white70, fontWeight: FontWeight.bold, fontSize: 10)),
                )),
              ))).toList()),
              const SizedBox(height: 8),
              // Gift Catalogue heading and its toolbar are intentionally removed.
              // Only the gift grid scrolls; room remains visible above this half-sheet.
              Expanded(child: filtered.isEmpty
                ? const Center(child: Text('No gifts in this category yet', style: TextStyle(color: Colors.white60)))
                : GridView.builder(
                    padding: const EdgeInsets.only(bottom: 8),
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 4, crossAxisSpacing: 8, mainAxisSpacing: 8, childAspectRatio: .60),
                    itemCount: filtered.length,
                    itemBuilder: (_, i) {
                      final gift = filtered[i];
                      final chosen = selectedGift?['id']?.toString() == gift['id']?.toString();
                      final image = '${gift['image_url'] ?? ''}';
                      final price = int.tryParse('${gift['coin_price']}') ?? 0;
                      return InkWell(onTap: () => refresh(() => selectedGift = gift), child: Container(
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(color: chosen ? const Color(0xFF3B3040) : const Color(0xFF292137), borderRadius: BorderRadius.circular(12), border: Border.all(color: chosen ? const Color(0xFF8BE044) : const Color(0xFF59452F), width: chosen ? 2.2 : 1)),
                        child: Column(children: [
                          Expanded(child: image.startsWith('https://') ? Image.network(image, fit: BoxFit.contain, errorBuilder: (_, __, ___) => const Icon(Icons.card_giftcard, color: Color(0xFFD7B66D), size: 34)) : const Icon(Icons.card_giftcard, color: Color(0xFFD7B66D), size: 34)),
                          Text('${gift['name'] ?? 'Gift'}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 9)),
                          Text('$price', style: const TextStyle(color: Color(0xFFF5D58E), fontSize: 10, fontWeight: FontWeight.bold)),
                        ]),
                      ));
                    },
                  )),
              const Divider(color: Color(0xFF59452F), height: 10),
              // Fixed bottom bar: coins left, quantity and send right.
              Row(children: [
                Expanded(child: Row(children: [Image.asset('assets/mindo_coin.png', width: 20, height: 20, fit: BoxFit.contain), const SizedBox(width: 4), Flexible(child: Text('$myCoins', overflow: TextOverflow.ellipsis, style: const TextStyle(color: Color(0xFFFFE3A5), fontWeight: FontWeight.bold, fontSize: 12))), IconButton(onPressed: () {}, icon: const Icon(Icons.add_circle_outline, color: Color(0xFFD7B66D), size: 18), padding: EdgeInsets.zero, constraints: const BoxConstraints(minWidth: 26, minHeight: 28))])),
                Container(padding: const EdgeInsets.symmetric(horizontal: 5), decoration: BoxDecoration(color: const Color(0xFF302541), borderRadius: BorderRadius.circular(10), border: Border.all(color: const Color(0xFFD7B66D))), child: DropdownButtonHideUnderline(child: DropdownButton<int>(value: quantity, dropdownColor: const Color(0xFF302541), style: const TextStyle(color: Colors.white, fontSize: 12), items: [1, 5, 7, 10, 17, 20, 50, 100, 177].map((n) => DropdownMenuItem(value: n, child: Text('$n'))).toList(), onChanged: (v) => refresh(() => quantity = v ?? 1)))),
                const SizedBox(width: 8),
                ElevatedButton(onPressed: selectedGift == null || selectedRecipients.isEmpty ? null : () async {
                  // Snapshot this tap's selection. Every deliberate tap creates its own
                  // idempotency key and request; no busy state disables rapid gifting.
                  final giftIdForTap = '${selectedGift!['id']}';
                  final recipientsForTap = List<String>.from(selectedRecipients);
                  final quantityForTap = quantity;
                  final tapKey = 'gift-${DateTime.now().microsecondsSinceEpoch}-${identityHashCode(Object())}';
                  try {
                    final result = await api.sendRoomGift(widget.token, giftId: giftIdForTap, roomId: widget.roomId, receiverUids: recipientsForTap, quantity: quantityForTap, idempotencyKey: tapKey);
                    if (!mounted) return;
                    final spent = result['total_debit'] ?? (total * recipientsForTap.length);
                    _roomMessage('Gift sent successfully! $spent Coins used.');
                    await _loadRoomTotalCoins();
                    await loadRoomMembers();
                    _pollRoomGiftEvents();
                  } catch (e) {
                    if (!mounted) return;
                    _roomMessage(e.toString().replaceFirst('Exception: ', ''));
                  }
                }, style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF83D63C), foregroundColor: const Color(0xFF18220F), disabledBackgroundColor: const Color(0xFF42652F), disabledForegroundColor: Colors.white70, padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11))), child: const Text('SEND', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: .5))),
              ]),
            ]),
          ),
        ));
      }),
    );
  }

  @override
  Widget build(
    BuildContext context,
  ) {
    return PopScope<void>(
      canPop: false,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        if (_roomChatOpen) {
          _closeRoomChatInput();
          return;
        }
        _minimizeRoom();
      },
      // Do not attach a room-wide tap-to-dismiss handler here: it also
      // receives taps intended for the chat TextField and immediately steals focus.
      child: Stack(
        fit: StackFit.expand,
        children: [
          // One continuous room-theme layer sits behind the complete room UI,
          // including the header, trophy/members controls and bottom controls.
          // Keep the room UI transparent so the selected room/theme
          // background remains visible behind seats, chat and bottom controls.
          Positioned.fill(
            child: _selectedCustomRoomTheme != null
                ? Image.file(_selectedCustomRoomTheme!, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const ColoredBox(color: Colors.transparent))
                : _selectedRemoteRoomThemeUrl != null
                    ? Image.network(_selectedRemoteRoomThemeUrl!, fit: BoxFit.cover, errorBuilder: (_, __, ___) => const ColoredBox(color: Colors.transparent))
                    : DecoratedBox(
                    decoration: BoxDecoration(
                      gradient: _selectedMindoTheme == 0
                          ? null
                          : _mindoThemeGradients[_selectedMindoTheme % _mindoThemeGradients.length],
                      color: _selectedMindoTheme == 0 ? Colors.transparent : null,
                    ),
                  ),
          ),
          Scaffold(
      resizeToAvoidBottomInset: true,
      backgroundColor: Colors.transparent,
      extendBody: true,
      appBar: AppBar(
        automaticallyImplyLeading: false,
        toolbarHeight: 76,
        titleSpacing: 0,
        centerTitle: false,
        elevation: 0,
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        foregroundColor: Colors.white,
        title: SizedBox(
  width: 220,
  height: 76,
  child: Stack(
    fit: StackFit.expand,
    children: [
      // Approved transparent PNG header frame.
      Image.asset(
        'assets/room_top_name_header.png',
        fit: BoxFit.fill,
      ),

      // Room DP sits inside the transparent circular opening.
      Positioned(
        left: 7.34, // DP shifted 1% left across the 220px header width.
        top: 16.04,
        width: 44.83, // DP enlarged by 1.5% from its previous size.
        height: 44.83,
        child: ClipOval(
          child: widget.coverImageUrl != null &&
                  widget.coverImageUrl!.isNotEmpty
              ? Image.network(
                  widget.coverImageUrl!,
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(
                    color: const Color(0xFF321449),
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.home_work,
                      color: Colors.white,
                      size: 23,
                    ),
                  ),
                )
              : Container(
                  color: const Color(0xFF321449),
                  alignment: Alignment.center,
                  child: const Icon(
                    Icons.home_work,
                    color: Colors.white,
                    size: 23,
                  ),
                ),
        ),
      ),

      // Dynamic room name over the black carbon-fiber bar.
      Positioned(
        left: 80,
        right: 42,
        top: 15,
        height: 25,
        child: Align(
          alignment: Alignment.centerLeft,
          child: ScrollingRainbowRoomName(
            text: widget.roomName,
            fontSize: 15,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),

      // Dynamic room ID beside the embedded ID emblem.
      Positioned(
        left: 93.4,
        right: 42,
        bottom: 19.46, // ID shifted up by 2% of the 76px header height.
        height: 18,
        child: Align(
          alignment: Alignment.centerLeft,
          child: AnimatedRainbowText(
            text: widget.ownerPublicUid,
            fontSize: 11.9022,
            fontWeight: FontWeight.bold,
          ),
        ),
      ),

      // Keep the existing bookmark action and follow state.
      Positioned(
        right: 9.2,
        top: 22.03, // Bookmark shifted down by 0.7% of the 76px header height.
        child: GestureDetector(
          onTap: _toggleRoomFollowFromHeader,
          child: Container(
            width: 31,
            height: 31,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0xFF321449),
              border: Border.all(
                color: const Color(0xFFFFD36A),
                width: 1.3,
              ),
              boxShadow: [
                BoxShadow(
                  color: const Color(0xFFFF4FD8).withOpacity(.30),
                  blurRadius: 7,
                ),
              ],
            ),
            child: Center(
              child: _roomFollowLoading
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Color(0xFFFFD36A),
                      ),
                    )
                  : Icon(
                      _isRoomFollowed
                          ? Icons.bookmark_rounded
                          : Icons.bookmark_border_rounded,
                      size: 18,
                      color: const Color(0xFFFFD36A),
                    ),
            ),
          ),
        ),
      ),
    ],
  ),
),
actions: [
  // Share button with gold circular outline.
  Padding(
    padding: const EdgeInsets.only(right: 4),
    child: Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: const Color(0xFFFFD36A), width: 1.5),
      ),
      child: IconButton(
        padding: EdgeInsets.zero,
        onPressed: () {},
        tooltip: 'Share Room',
        icon: const Icon(Icons.share, size: 21, color: Colors.white),
      ),
    ),
  ),

  // Off / Room Options with gold circular outline.
  Container(
    width: 40,
    height: 40,
    margin: const EdgeInsets.only(right: 6),
    decoration: BoxDecoration(
      shape: BoxShape.circle,
      border: Border.all(color: const Color(0xFFFFD36A), width: 1.5),
    ),
    child: IconButton(
    padding: EdgeInsets.zero,
    onPressed: () {
      showModalBottomSheet(
        context: context,
        backgroundColor: const Color(0xFF171225),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(
            top: Radius.circular(24),
          ),
        ),
        builder: (context) {
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                20,
                12,
                20,
                20,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 45,
                    height: 5,
                    decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),

                  const SizedBox(height: 20),

                  const Text(
                    'Room Options',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),

                  const SizedBox(height: 15),


                  ListTile(
                    leading: const Icon(
                      Icons.keyboard_arrow_down_rounded,
                      color: Colors.white,
                    ),
                    title: const Text(
                      'Minimize Room',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                      ),
                    ),
                    onTap: () async {
                      Navigator.pop(context);
                      // Let the options sheet finish closing before the
                      // smooth minimize route begins.
                      await Future.delayed(const Duration(milliseconds: 220));
                      if (mounted) await _minimizeRoom();
                    },
                  ),

                  ListTile(
                    leading: const Icon(
                      Icons.exit_to_app_rounded,
                      color: Colors.redAccent,
                    ),
                    title: const Text(
                      'Exit Room',
                      style: TextStyle(
                        color: Colors.redAccent,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    onTap: () async {
                      // Close the options sheet first, then leave directly.
                      Navigator.pop(context);
                      await Future.delayed(const Duration(milliseconds: 180));
                      if (mounted) await _exitRoomToHome();
                    },
                  ),

                  ListTile(
                    leading: const Icon(
                      Icons.close_rounded,
                      color: Colors.white54,
                    ),
                    title: const Text(
                      'Cancel',
                      style: TextStyle(
                        color: Colors.white70,
                        fontSize: 16,
                      ),
                    ),
                    onTap: () {
                      Navigator.pop(context);
                    },
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
    icon: const Icon(
      Icons.power_settings_new_rounded,
      color: Colors.white,
      size: 21,
    ),
    ),
  ),
],
      ),
      body: Stack(
        children: [
          // Explicitly keep the complete seats/chat/bottom-controls surface
          // transparent. This prevents an inherited Material canvas from
          // painting a solid purple panel over the room theme.
          Material(
            type: MaterialType.transparency,
            color: Colors.transparent,
            child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 0),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                // Compact merged trophy + room coin total pill.
                Transform.translate(
                  offset: const Offset(0, -12), // 30% total: 15% previous + 15% additional.
                  child: InkWell(
                  borderRadius: BorderRadius.circular(22),
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => RoomRankingScreen(
                          token: widget.token,
                          roomId: widget.roomId,
                          roomName: widget.roomName,
                          onOpenMiniProfile: (member) {
                            Navigator.of(context).pop();
                            WidgetsBinding.instance.addPostFrameCallback((_) {
                              if (mounted) _openMiniProfile(member,
                                seatNumber: int.tryParse('${member['seat_number'] ?? ''}'));
                            });
                          },
                        ),
                      ),
                    );
                  },
                  child: Container(
                    width: 120,
                    height: 40,
                    padding: const EdgeInsets.symmetric(horizontal: 9),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1A1025).withOpacity(.88),
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(
                        color: const Color(0xFFFFD36A),
                        width: 1.5,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFFFFC83D).withOpacity(.20),
                          blurRadius: 7,
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        const Icon(
                          Icons.emoji_events_rounded,
                          color: Color(0xFFFFD36A),
                          size: 22,
                        ),
                        const SizedBox(width: 8),
                        Container(
                          width: 1,
                          height: 22,
                          color: const Color(0xFFFFD36A).withOpacity(.85),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              _formatRoomTotalCoins(_roomTotalCoins),
                              maxLines: 1,
                              style: const TextStyle(
                                color: Color(0xFFFFD83D),
                                fontSize: 15,
                                fontWeight: FontWeight.w900,
                                letterSpacing: .2,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  ),
                ),

                // Members button aligned below the power button.
                Transform.translate(
                  offset: const Offset(0, -11.4), // 30% total: 15% previous + 15% additional.
                  child: InkWell(
                  borderRadius: BorderRadius.circular(30),
                  onTap: () {
                    Navigator.push(
                      context,
                      MaterialPageRoute(
                        builder: (_) => RoomMembersScreen(
                          token: widget.token,
                          roomId: widget.roomId,
                          roomName: widget.roomName,
                        ),
                      ),
                    );
                  },
                  child: SizedBox(
                    width: 38,
                    height: 38,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: const Color(0xFFFFD36A),
                              width: 1.6,
                            ),
                          ),
                          child: const Icon(
                            Icons.groups_rounded,
                            color: Colors.white,
                            size: 21,
                          ),
                        ),
                        Positioned(
                          right: -5,
                          top: -5,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 1,
                            ),
                            decoration: const BoxDecoration(
                              color: Color(0xFFFFD36A),
                              shape: BoxShape.circle,
                            ),
                            constraints: const BoxConstraints(
                              minWidth: 16,
                              minHeight: 16,
                            ),
                            child: Text(
                              '$roomMemberCount',
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Color(0xFF211A35),
                                fontSize: 8.5,
                                fontWeight: FontWeight.w900,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 7),
          Expanded(
            child: Column(
              children: [
                // Render seats at their natural row height rather than
                // reserving a large flexible panel. This keeps tabs close to
                // the last seat row for every supported seat count.
                // The grid never scrolls or moves independently.
                GridView.builder(
                  shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              primary: false,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 5,
                crossAxisSpacing: 4,
                mainAxisSpacing: 4,
                childAspectRatio: widget.seatCount >= 25
                    ? 0.95
                    : widget.seatCount >= 15
                        ? 0.88
                        : 0.72,
              ),
              itemCount: widget.seatCount,
              itemBuilder:
                  (context, index) {
                final speaker = 'Seat ${index + 1}';

final member = seatMembers[index + 1];
return InkWell(
  onTap: () {
    if (member != null) { _openMiniProfile(member, seatNumber: index + 1); }
    else { _showSeatActionSheet(seatNumber: index + 1, member: null); }
  },
child: Column(
  children: [
    Builder(
      builder: (context) {
        final member = seatMembers[index + 1];
        // Occupied: show only the member avatar (no chair artwork or golden bubble).
        if (member != null) {
          final avatarUrl = member['avatar_url']?.toString() ?? '';
          final memberId = member['id']?.toString() ?? '';
          // Keep the avatar slot exactly 48x48 at all times. Speaking waves
          // paint outside that fixed slot, so neither the DP nor its seat/name
          // can move when the speaking state changes.
          return SizedBox(
            width: 48,
            height: 48,
            child: Stack(
              clipBehavior: Clip.none,
              alignment: Alignment.center,
              children: [
                if (_memberIsSpeaking(member))
                  AnimatedBuilder(
                    animation: _voiceWaveController,
                    builder: (context, child) => Transform.scale(
                      scale: 0.96 + (_voiceWaveController.value * 0.08),
                      child: Opacity(
                        opacity: 0.72 + (_voiceWaveController.value * 0.28),
                        child: child,
                      ),
                    ),
                    child: SizedBox(
                      width: 48,
                      height: 48,
                      child: Stack(clipBehavior: Clip.none, children: [
                          // Enlarged 3-ring neon speaking effect, painted outside
                          // the fixed 48px avatar slot (DP and seat layout do not move).
                          Positioned(
                            left: -19,
                            top: -19,
                            child: Container(
                              width: 86,
                              height: 86,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: const Color(0xFFFF4FCB), width: 2.6),
                                boxShadow: [
                                  BoxShadow(color: const Color(0xFFFF4FCB).withOpacity(.38), blurRadius: 16, spreadRadius: 1),
                                  BoxShadow(color: const Color(0xFF8B45FF).withOpacity(.20), blurRadius: 22),
                                ],
                              ),
                            ),
                          ),
                          Positioned(
                            left: -13,
                            top: -13,
                            child: Container(
                              width: 74,
                              height: 74,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: const Color(0xFF45D9FF), width: 2.3),
                                boxShadow: [
                                  BoxShadow(color: const Color(0xFF45D9FF).withOpacity(.34), blurRadius: 13),
                                ],
                              ),
                            ),
                          ),
                          Positioned(
                            left: -7,
                            top: -7,
                            child: Container(
                              width: 62,
                              height: 62,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                border: Border.all(color: const Color(0xFFFFD45C), width: 2),
                                boxShadow: [
                                  BoxShadow(color: const Color(0xFFFFD45C).withOpacity(.24), blurRadius: 9),
                                ],
                              ),
                            ),
                          ),
                      ]),
                    ),
                  ),
                CircleAvatar(
                  radius: 24,
                  backgroundColor: Colors.deepPurple.shade300,
                  backgroundImage: avatarUrl.isNotEmpty ? NetworkImage(avatarUrl) : null,
                  child: avatarUrl.isEmpty
                      ? const Icon(Icons.person, color: Colors.white, size: 32)
                      : null,
                ),
                if (mutedSeatNumbers.contains(index + 1))
                  Positioned(
                    right: -3,
                    bottom: -2,
                    child: Container(
                      width: 19,
                      height: 19,
                      decoration: BoxDecoration(color: const Color(0xFFE53935), shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 1.4)),
                      child: const Icon(Icons.mic_off_rounded, color: Colors.white, size: 12),
                    ),
                  ),
              if (memberId.isNotEmpty && _activeReactions[memberId] != null)
                Positioned(
                  top: -34,
                  child: TweenAnimationBuilder<double>(
                    tween: Tween(begin: .5, end: 1),
                    duration: const Duration(milliseconds: 350),
                    builder: (_, scale, child) => Transform.scale(scale: scale, child: child),
                    child: Text(
                      _activeReactions[memberId]!,
                      style: const TextStyle(
                        fontSize: 30,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 8)],
                      ),
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        // Locked: a compact golden glass bubble with a lock, rendered in Flutter.
        if (blockedSeatNumbers.contains(index + 1)) {
          return Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const RadialGradient(
                colors: [
                  Color(0xFFFFF3B0),
                  Color(0xFFFFC83D),
                  Color(0xFF9A5700),
                ],
                stops: [0.0, 0.62, 1.0],
              ),
              border: Border.all(color: const Color(0xFFFFF1A6), width: 1.4),
              boxShadow: const [
                BoxShadow(color: Color(0xFFFFC83D), blurRadius: 9, spreadRadius: 1),
                BoxShadow(color: Color(0xAAFFFFFF), blurRadius: 3),
              ],
            ),
            alignment: Alignment.center,
            child: const Icon(
              Icons.lock_rounded,
              color: Color(0xFF4A2A00),
              size: 24,
            ),
          );
        }

        // Empty: display the royal chair at the same 48px diameter as an occupied user's DP.
        return SizedBox(
          width: 48,
          height: 48,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fill(
                child: Image.asset(
                  'assets/room_screen_royal_chair.png',
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.high,
                  errorBuilder: (_, __, ___) => const Icon(
                    Icons.event_seat_rounded,
                    color: Color(0xFFFFD36A),
                    size: 42,
                  ),
                ),
              ),
              if (mutedSeatNumbers.contains(index + 1))
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    width: 21,
                    height: 21,
                    decoration: BoxDecoration(
                      color: const Color(0xFFE53935),
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 1.4),
                      boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 3)],
                    ),
                    child: const Icon(
                      Icons.mic_off_rounded,
                      color: Colors.white,
                      size: 13,
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    ),
    // Keep the username below the full speaking-wave diameter.
    // This reserved gap is constant, so the name never jumps when speaking starts/stops.
    SizedBox(height: widget.seatCount >= 20 ? 8 : widget.seatCount >= 15 ? 12 : 24),
    Builder(builder: (context) {
      final member = seatMembers[index + 1];
      final displayName = (member?['display_name'] ?? member?['username'] ?? speaker).toString();
      final role = (member?['room_role'] ?? 'member').toString().toLowerCase();
      return Row(mainAxisSize: MainAxisSize.min, children: [
        Flexible(child: Text(blockedSeatNumbers.contains(index + 1) ? 'Locked' : displayName,
          maxLines: 1, overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white, fontSize: 11))),
        if (role == 'owner') const Icon(Icons.workspace_premium, color: Color(0xFFFFD36A), size: 11),
        if (role == 'moderator' || role == 'admin') const Icon(Icons.admin_panel_settings, color: Color(0xFFB88CFF), size: 11),
      ]);
    }),
  ],
),
);
                      
              },
            ),
                // Compact text-only activity filters sit directly beneath the last seat row.
                Padding(
                  padding: EdgeInsets.only(
                    left: MediaQuery.of(context).size.width * 0.05 + 2,
                    right: 8,
                    top: 0,
                    bottom: 0,
                  ),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Row(mainAxisSize: MainAxisSize.min, children: ['All', 'Chat', 'Gift'].map((tab) {
                      final selected = _roomFeedTab == tab;
                      return AnimatedContainer(
                        duration: const Duration(milliseconds: 300),
                        curve: Curves.easeInOut,
                        margin: const EdgeInsets.only(right: 10),
                        child: InkWell(
                          onTap: () => setState(() => _roomFeedTab = tab),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 2, horizontal: 1),
                            child: Text(tab, style: TextStyle(
                              color: selected ? const Color(0xFFFFD36A) : Colors.white70,
                              fontSize: 14,
                              fontWeight: FontWeight.w800,
                            )),
                          ),
                        ),
                      );
                    }).toList()),
                  ),
                ),
                // Feed tabs remain fixed; the system notice is a normal first
                // item in the All ListView and scrolls with the whole feed.
                Expanded(
                  // Keep the existing top boundary and let the feed use the
                  // full remaining height. The bottom controls are a separate
                  // overlay, so no extra bottom inset should shorten this feed.
                  child: RoomChatSheet(
                      key: _roomChatKey,
                      token: widget.token,
                      roomId: widget.roomId,
                      selectedFeed: _roomFeedTab,
                      giftEvents: _roomGiftFeed,
                      entryEvents: _roomEntryFeed,
                      systemNotice: _roomSystemNotice,
                      showComposer: _roomChatOpen,
                      emojiMode: _roomChatOpen && _roomCustomEmojiOpen,
                      onToggleEmoji: () => setState(() => _roomCustomEmojiOpen = !_roomCustomEmojiOpen),
                      onMessageSent: () {
                        // Keep the custom keyboard open after a successful send.
                      },
                      onTapOutside: _closeRoomChatInput,
                      onOpenMiniProfile: (member) => _openMiniProfile(member),
                  ),
                ),
              ],
            ),
          ),

// Keep the room controls completely out of the keyboard layout. The
// transparent PNG artwork is shown only when the keyboard is dismissed.
if (!_roomChatOpen)
SafeArea(
  top: false,
  minimum: const EdgeInsets.only(bottom: 4),
  child: Padding(
    padding: const EdgeInsets.symmetric(horizontal: 4),
    child: LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      // Compact bottom controls: six main buttons stay on the bottom row,
      // while Game/Gift use their own narrow vertical asset on the right.
      final rowWidth = width * 0.78; // Keep the six-button artwork at its current compact size.
      final rowLeft = width * 0.02; // Move the complete main-button PNG 8% left from its previous position.
      final rowHeight = rowWidth * 280 / 1915;
      final sideWidth = width * 0.18 * 1.02; // Game/Gift artwork 2% larger.
      final sideHeight = sideWidth * 1.65;
      final height = sideHeight > rowHeight ? sideHeight : rowHeight;
      final smallHitSize = width * 0.105;
      final largeHitSize = width * 0.12;
      final rowCenterY = (height - rowHeight / 2) / height;
      final sideCenterX = 1 - (sideWidth / 2 / width) - 0.02; // Keep Game/Gift tap targets aligned after shifting 2% left.

      Positioned hitTarget({
        required double x,
        required double y,
        required double size,
        required VoidCallback onTap,
      }) {
        return Positioned(
          left: width * x - size / 2,
          top: height * y - size / 2,
          width: size,
          height: size,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: const SizedBox.expand(),
          ),
        );
      }

      // Reserve only the horizontal button-row height in the room Column.
      // The taller Game/Gift artwork paints upward from the same bottom edge
      // without stealing the chat feed's available height.
      return SizedBox(
        width: width,
        height: rowHeight,
        child: OverflowBox(
          alignment: Alignment.bottomCenter,
          minHeight: height,
          maxHeight: height,
          child: SizedBox(
            width: width,
            height: height,
            child: Stack(
              fit: StackFit.expand,
          children: [
            Positioned(
              left: rowLeft,
              bottom: 0,
              width: rowWidth,
              height: rowHeight,
              child: Image.asset(
                'assets/mindo_room_bottom_buttons.png',
                fit: BoxFit.contain,
                alignment: Alignment.bottomLeft,
              ),
            ),
            Positioned(
              right: width * 0.02,
              bottom: 0,
              width: sideWidth,
              height: sideHeight,
              child: Image.asset(
                'assets/mindo_room_bottom_gift_game_buttons.png',
                fit: BoxFit.contain,
                alignment: Alignment.bottomRight,
              ),
            ),
            // OFF-state glyphs are centered on the visible speaker/mic artwork,
            // independently of the transparent tap-target coordinates.
            if (!speakerOn)
              Positioned(
                left: rowLeft + rowWidth * 0.255 - 12.6072 - width * 0.02 + width * 0.015,
                top: height - rowHeight / 2 - 12.36 - height * 0.01,
                width: 24.72,
                height: 24.72,
                child: IgnorePointer(
                  child: Center(
                    child: SizedBox(
                      width: 25.2144,
                      height: 25.2144,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Transform.rotate(
                            angle: 0.785398,
                            child: Container(
                              width: 3.708,
                              height: 18.9108,
                              decoration: BoxDecoration(
                                color: const Color(0xFFF5F1E8),
                                borderRadius: BorderRadius.circular(3),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black87, blurRadius: 2),
                                ],
                              ),
                            ),
                          ),
                          Transform.rotate(
                            angle: -0.785398,
                            child: Container(
                              width: 3.708,
                              height: 18.9108,
                              decoration: BoxDecoration(
                                color: const Color(0xFFF5F1E8),
                                borderRadius: BorderRadius.circular(3),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black87, blurRadius: 2),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            if (!microphoneOn)
              Positioned(
                left: rowLeft + rowWidth * 0.420 - 12.6072 - width * 0.02 + width * 0.015,
                top: height - rowHeight / 2 - 12.36 - height * 0.01,
                width: 24.72,
                height: 24.72,
                child: IgnorePointer(
                  child: Center(
                    child: SizedBox(
                      width: 25.2144,
                      height: 25.2144,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          Transform.rotate(
                            angle: 0.785398,
                            child: Container(
                              width: 3.708,
                              height: 18.9108,
                              decoration: BoxDecoration(
                                color: const Color(0xFFF5F1E8),
                                borderRadius: BorderRadius.circular(3),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black87, blurRadius: 2),
                                ],
                              ),
                            ),
                          ),
                          Transform.rotate(
                            angle: -0.785398,
                            child: Container(
                              width: 3.708,
                              height: 18.9108,
                              decoration: BoxDecoration(
                                color: const Color(0xFFF5F1E8),
                                borderRadius: BorderRadius.circular(3),
                                boxShadow: const [
                                  BoxShadow(color: Colors.black87, blurRadius: 2),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            hitTarget(x: (rowLeft + rowWidth * 0.090) / width, y: rowCenterY, size: smallHitSize, onTap: _openRoomChat),
            hitTarget(
              x: (rowLeft + rowWidth * 0.255) / width,
              y: rowCenterY,
              size: smallHitSize,
              onTap: _toggleRoomSpeaker,
            ),
            hitTarget(
              x: (rowLeft + rowWidth * 0.420) / width,
              y: rowCenterY,
              size: smallHitSize,
              onTap: _toggleRoomMicrophone,
            ),
            hitTarget(x: (rowLeft + rowWidth * 0.590) / width, y: rowCenterY, size: smallHitSize, onTap: _openEmojiPicker),
            hitTarget(x: (rowLeft + rowWidth * 0.755) / width, y: rowCenterY, size: smallHitSize, onTap: _showSeatRequests),
            hitTarget(
              x: (rowLeft + rowWidth * 0.920) / width,
              y: rowCenterY,
              size: smallHitSize,
              onTap: () {
                showModalBottomSheet(
                  context: context,
                  isScrollControlled: true,
                  backgroundColor: Colors.transparent,
                  barrierColor: Colors.black.withOpacity(0.72),
                  builder: (sheetContext) {
                    final menuItems = <({IconData icon, String title, VoidCallback onTap})>[
                      (icon: Icons.music_note_rounded, title: 'Music', onTap: () {
                        Navigator.pop(sheetContext);
                        Navigator.push(
                          this.context,
                          _MindoNonBlockingMusicRoute<void>(
                            builder: (_) => MindoMusicPlayerScreen(
                              token: widget.token,
                              roomId: widget.roomId,
                              roomName: widget.roomName,
                            ),
                          ),
                        );
                      }),
                      (icon: Icons.image_rounded, title: 'Send Photo', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Send Photo will be connected to room chat.')),
                        );
                      }),
                      (icon: Icons.settings_rounded, title: 'Setting', onTap: () {
                        Navigator.pop(sheetContext);
                        Navigator.push(
                          this.context,
                          MaterialPageRoute(
                            builder: (pageContext) => RoomSettingsScreen(
                              roomName: widget.roomName,
                              seatCount: widget.seatCount,
                              greeting: '',
                              roomPassword: '',
                            ),
                          ),
                        );
                      }),
                      (icon: Icons.auto_awesome_rounded, title: 'Effect Switch', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Effect Switch will be connected here.')),
                        );
                      }),
                      (icon: Icons.delete_sweep_rounded, title: 'Clear Chat', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Clear Chat action will be connected here.')),
                        );
                      }),
                      (icon: Icons.mic_off_rounded, title: 'Clear Mic', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Clear Mic action will be connected here.')),
                        );
                      }),
                      (icon: Icons.logout_rounded, title: 'Kick out User', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Kick out User will be connected here.')),
                        );
                      }),
                      (icon: Icons.layers_rounded, title: 'Theme', onTap: () {
                        Navigator.pop(sheetContext);
                        _openRoomThemeScreen();
                      }),
                      (icon: Icons.groups_rounded, title: 'Admin', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Room Admin management will be connected here.')),
                        );
                      }),
                      (icon: Icons.block_rounded, title: 'Blacklist', onTap: () {
                        Navigator.pop(sheetContext);
                        ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(content: Text('Room Blacklist will be connected here.')),
                        );
                      }),
                    ];

                    return SafeArea(
                      top: false,
                      child: Container(
                        margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                        padding: const EdgeInsets.fromLTRB(12, 12, 12, 18),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                            colors: [Color(0xFF260B3B), Color(0xFF10091D), Color(0xFF1C0A2C)],
                          ),
                          borderRadius: BorderRadius.circular(28),
                          border: Border.all(color: const Color(0xFFFFD36A), width: 1.5),
                          boxShadow: const [
                            BoxShadow(color: Color(0x994B0B78), blurRadius: 24, spreadRadius: 2),
                          ],
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 78,
                              height: 5,
                              margin: const EdgeInsets.only(bottom: 18),
                              decoration: BoxDecoration(
                                color: const Color(0xFFB66AE8),
                                borderRadius: BorderRadius.circular(10),
                              ),
                            ),
                            GridView.builder(
                              shrinkWrap: true,
                              physics: const NeverScrollableScrollPhysics(),
                              itemCount: menuItems.length,
                              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                                crossAxisCount: 4,
                                crossAxisSpacing: 9,
                                mainAxisSpacing: 12,
                                childAspectRatio: 0.92,
                              ),
                              itemBuilder: (context, index) {
                                final item = menuItems[index];
                                return InkWell(
                                  borderRadius: BorderRadius.circular(20),
                                  onTap: item.onTap,
                                  child: Container(
                                    decoration: BoxDecoration(
                                      gradient: const LinearGradient(
                                        begin: Alignment.topLeft,
                                        end: Alignment.bottomRight,
                                        colors: [Color(0xFF35104D), Color(0xFF160A25)],
                                      ),
                                      borderRadius: BorderRadius.circular(20),
                                      border: Border.all(color: const Color(0xFFB94BFF), width: 1.4),
                                      boxShadow: const [
                                        BoxShadow(color: Color(0x664B0B78), blurRadius: 10, spreadRadius: 1),
                                      ],
                                    ),
                                    padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 9),
                                    child: Column(
                                      mainAxisAlignment: MainAxisAlignment.center,
                                      children: [
                                        Icon(item.icon, color: const Color(0xFFFFD45C), size: 30),
                                        const SizedBox(height: 8),
                                        Text(
                                          item.title,
                                          textAlign: TextAlign.center,
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
            hitTarget(
              x: sideCenterX,
              y: (height - sideHeight * 0.75) / height,
              size: largeHitSize,
              onTap: () {
                showDialog(
                  context: context,
                  builder: (dialogContext) => AlertDialog(
                    backgroundColor: const Color(0xFF171225),
                    title: const Text('Games', style: TextStyle(color: Colors.white)),
                    content: const Text(
                      'Game feature will be connected here.',
                      style: TextStyle(color: Colors.white70),
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text('OK'),
                      ),
                    ],
                  ),
                );
              },
            ),
            hitTarget(
              x: sideCenterX,
              y: (height - sideHeight * 0.25) / height,
              size: largeHitSize,
              onTap: _openRoomGiftSheet,
            ),
            ],
          ),
        ),
      ),
      );
    },
    ),
  ),
),
],
          ),
          ),
          if (_activeGiftEvent != null)
            Positioned(
              left: 16,
              right: 16,
              top: 10,
              child: IgnorePointer(
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 300),
                  child: Container(
                    key: ValueKey('${_activeGiftEvent!['id']}'),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: const Color(0xEE171225),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFFFFD36A), width: 1.4),
                      boxShadow: const [BoxShadow(color: Colors.black45, blurRadius: 12)],
                    ),
                    child: Row(children: [
                      SizedBox(
                        width: 88,
                        height: 88,
                        child: RoomGiftAnimation(event: _activeGiftEvent!),
                      ),
                      const SizedBox(width: 10),
                      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                        Text(
                          '${_activeGiftEvent!['sender_name'] ?? _activeGiftEvent!['sender_username'] ?? 'User'} sent ${_activeGiftEvent!['gift_name'] ?? 'a gift'}',
                          maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 13),
                        ),
                        Text(
                          'To ${_activeGiftEvent!['receiver_name'] ?? _activeGiftEvent!['receiver_username'] ?? 'member'}  •  x${_activeGiftEvent!['quantity'] ?? 1}',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: Color(0xFFFFD36A), fontSize: 11),
                        ),
                      ])),
                    ]),
                  ),
                ),
              ),
            ),
        ],
      ),
          ),
        ],
        ),
    );
  }

Widget _roomButton({
  required IconData icon,
  required String label,
  required VoidCallback onTap,
  bool active = false,
  bool danger = false,
}) {
  return GestureDetector(
    onTap: onTap,
    child: Icon(
      icon,
      color: danger
          ? Colors.red
          : active
              ? Colors.red
              : Colors.white,
      size: 28,
    ),
  );
}
}

class _MindoMiniProfileDiamondPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    // Multicolour jewel blooms create a luminous royal-purple / electric-blue base.
    final blooms = <({Offset center, Color color, double radius})>[
      (center: Offset(size.width * .04, size.height * .18), color: const Color(0xFFFF16C8), radius: size.width * .72),
      (center: Offset(size.width * .96, size.height * .22), color: const Color(0xFF087CFF), radius: size.width * .72),
      (center: Offset(size.width * .08, size.height * .86), color: const Color(0xFF8C19FF), radius: size.width * .70),
      (center: Offset(size.width * .92, size.height * .84), color: const Color(0xFF00BFFF), radius: size.width * .70),
    ];
    for (final bloom in blooms) {
      final paint = Paint()
        ..shader = RadialGradient(
          colors: [bloom.color.withOpacity(.30), bloom.color.withOpacity(.10), Colors.transparent],
          stops: const [0, .42, 1],
        ).createShader(Rect.fromCircle(center: bloom.center, radius: bloom.radius));
      canvas.drawCircle(bloom.center, bloom.radius, paint);
    }

    // Fine diamond lattice stays subtle beneath the colourful light effects.
    final diamondPaint = Paint()
      ..color = const Color(0x28D9D0FF)
      ..style = PaintingStyle.stroke
      ..strokeWidth = .65;
    const step = 38.0;
    for (double y = -step; y < size.height + step; y += step) {
      for (double x = -step; x < size.width + step; x += step) {
        final path = Path()
          ..moveTo(x, y - step / 2)
          ..lineTo(x + step / 2, y)
          ..lineTo(x, y + step / 2)
          ..lineTo(x - step / 2, y)
          ..close();
        canvas.drawPath(path, diamondPaint);
      }
    }

    // Thick flowing neon rainbow ribbons across the top and bottom edges.
    Path makeRibbon(double y, double lift, bool top) {
      final p = Path();
      if (top) {
        p.moveTo(-size.width * .08, y + lift);
        p.cubicTo(size.width * .20, y - lift * 1.8, size.width * .42, y + lift * 1.4, size.width * .62, y - lift * .4);
        p.cubicTo(size.width * .78, y - lift * 1.8, size.width * .92, y + lift * 1.3, size.width * 1.08, y - lift * .2);
      } else {
        p.moveTo(-size.width * .08, y - lift);
        p.cubicTo(size.width * .18, y + lift * 1.6, size.width * .40, y - lift * 1.5, size.width * .60, y + lift * .35);
        p.cubicTo(size.width * .78, y + lift * 1.8, size.width * .92, y - lift * 1.2, size.width * 1.08, y + lift * .2);
      }
      return p;
    }
    final specs = <({Color color, double width, double lift, bool top})>[
      (color: const Color(0xFFFF18C8), width: 12, lift: 22, top: true),
      (color: const Color(0xFF00BFFF), width: 9, lift: 17, top: true),
      (color: const Color(0xFFFFD34E), width: 5, lift: 13, top: true),
      (color: const Color(0xFF8C35FF), width: 11, lift: 24, top: false),
      (color: const Color(0xFF00D9FF), width: 8, lift: 18, top: false),
      (color: const Color(0xFFFF28B8), width: 5, lift: 13, top: false),
    ];
    for (final spec in specs) {
      final path = makeRibbon(spec.top ? size.height * .055 : size.height * .945, spec.lift, spec.top);
      canvas.drawPath(path, Paint()
        ..color = spec.color.withOpacity(.70)
        ..style = PaintingStyle.stroke
        ..strokeWidth = spec.width
        ..strokeCap = StrokeCap.round
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 13));
      canvas.drawPath(path, Paint()
        ..color = spec.color.withOpacity(.92)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round);
    }

    // Glowing blue and pink arcs run down both sides of the card.
    final sides = <({Path path, Color color})>[
      (path: Path()..moveTo(2, size.height * .08)
        ..cubicTo(size.width * .20, size.height * .25, -size.width * .08, size.height * .70, 2, size.height * .91),
       color: const Color(0xFF00BFFF)),
      (path: Path()..moveTo(size.width - 2, size.height * .08)
        ..cubicTo(size.width * .78, size.height * .25, size.width * 1.08, size.height * .70, size.width - 2, size.height * .91),
       color: const Color(0xFFFF22C8)),
    ];
    for (final side in sides) {
      canvas.drawPath(side.path, Paint()
        ..color = side.color.withOpacity(.52)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 8
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 12));
      canvas.drawPath(side.path, Paint()
        ..color = side.color.withOpacity(.82)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5);
    }

    // Jewel sparkles along the rainbow bands.
    final sparkleColors = [const Color(0xFFFF4AD8), const Color(0xFF38D8FF),
      const Color(0xFFFFD05A), const Color(0xFF9B68FF)];
    for (int i = 0; i < 48; i++) {
      final x = (i * 43.0) % size.width;
      final y = i.isEven ? 9.0 + (i % 6) * 8.0 : size.height - 12.0 - (i % 6) * 8.0;
      canvas.drawCircle(Offset(x, y), i % 4 == 0 ? 2.0 : 1.2,
        Paint()..color = sparkleColors[i % sparkleColors.length].withOpacity(.90));
    }

    // Gold ornamental corner sweeps.
    final cornerPaint = Paint()
      ..color = const Color(0xCCFFD66B)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;
    final topLeft = Path()..moveTo(0, 92)..quadraticBezierTo(12, 24, 82, 8)..lineTo(size.width * .34, 8);
    final bottomRight = Path()..moveTo(size.width, size.height - 92)
      ..quadraticBezierTo(size.width - 12, size.height - 24, size.width - 82, size.height - 8)
      ..lineTo(size.width * .66, size.height - 8);
    canvas.drawPath(topLeft, cornerPaint);
    canvas.drawPath(bottomRight, cornerPaint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class ScrollingRainbowRoomName extends StatefulWidget {
  final String text;
  final double fontSize;
  final FontWeight fontWeight;

  const ScrollingRainbowRoomName({
    super.key,
    required this.text,
    required this.fontSize,
    required this.fontWeight,
  });

  @override
  State<ScrollingRainbowRoomName> createState() =>
      _ScrollingRainbowRoomNameState();
}

class _ScrollingRainbowRoomNameState extends State<ScrollingRainbowRoomName>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _textWidth = 0;
  double _viewportWidth = 0;
  double _travelDistance = 0;
  String _measuredText = '';

  TextStyle get _style => TextStyle(
        fontSize: widget.fontSize,
        fontWeight: widget.fontWeight,
        color: Colors.white,
      );

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _measureAndStart());
  }

  @override
  void didUpdateWidget(covariant ScrollingRainbowRoomName oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.fontWeight != widget.fontWeight) {
      _controller.stop();
      _controller.value = 0;
      _measuredText = '';
      WidgetsBinding.instance.addPostFrameCallback((_) => _measureAndStart());
    }
  }

  void _measureAndStart() {
    if (!mounted || _viewportWidth <= 0) return;
    final painter = TextPainter(
      text: TextSpan(text: widget.text, style: _style),
      maxLines: 1,
      textDirection: TextDirection.ltr,
    )..layout();
    _textWidth = painter.width;
    _travelDistance = _textWidth - _viewportWidth;
    _measuredText = widget.text;

    _controller.stop();
    _controller.value = 0;
    if (_travelDistance <= 1) return;

    // Scroll at a steady pace, then pause briefly before restarting.
    final totalTravel = _travelDistance + 28;
    _controller.duration = Duration(
      milliseconds: ((totalTravel / 34) * 1000).round().clamp(900, 30000),
    );
    _controller.repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if ((width - _viewportWidth).abs() > 0.5 ||
            _measuredText != widget.text) {
          _viewportWidth = width;
          WidgetsBinding.instance.addPostFrameCallback((_) => _measureAndStart());
        }

        return ClipRect(
          child: ShaderMask(
            blendMode: BlendMode.srcIn,
            shaderCallback: (bounds) => const LinearGradient(
              colors: [
                Color(0xFFFFD700),
                Color(0xFFFF69B4),
                Color(0xFF00E5FF),
                Color(0xFFFFD700),
              ],
            ).createShader(bounds),
            child: SizedBox(
              width: width,
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) {
                  final distance = _travelDistance > 1
                      ? (_travelDistance + 28) * _controller.value
                      : 0.0;
                  return Transform.translate(
                    offset: Offset(-distance, 0),
                    child: child,
                  );
                },
                child: SizedBox(
                  width: _textWidth > width ? _textWidth + 28 : width,
                  child: Text(
                    widget.text,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.visible,
                    style: _style,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class RoomCoverMarqueeRainbowText extends StatefulWidget {
  final String text;
  final double fontSize;
  final FontWeight fontWeight;
  final Duration rainbowDuration;
  final double scrollPixelsPerSecond;
  final Duration startPause;
  final bool alignStart;

  const RoomCoverMarqueeRainbowText({
    super.key,
    required this.text,
    required this.fontSize,
    required this.fontWeight,
    this.rainbowDuration = const Duration(seconds: 3),
    this.scrollPixelsPerSecond = 34,
    this.startPause = const Duration(seconds: 5),
    this.alignStart = false,
  });

  @override
  State<RoomCoverMarqueeRainbowText> createState() =>
      _RoomCoverMarqueeRainbowTextState();
}

class _RoomCoverMarqueeRainbowTextState
    extends State<RoomCoverMarqueeRainbowText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _scrollController;
  bool _isOverflowing = false;
  int _loopVersion = 0;
  double _textWidth = 0;
  double _availableWidth = 0;

  static const double _gap = 30;

  @override
  void initState() {
    super.initState();
    _scrollController = AnimationController(vsync: this, value: 0);
  }

  @override
  void didUpdateWidget(covariant RoomCoverMarqueeRainbowText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text ||
        oldWidget.fontSize != widget.fontSize ||
        oldWidget.fontWeight != widget.fontWeight) {
      _loopVersion++;
      _scrollController
        ..stop()
        ..value = 0;
      _isOverflowing = false;
    }
  }

  Future<void> _runMarquee(int version) async {
    final cycleDistance = _textWidth + _gap;
    if (cycleDistance <= 0) return;

    final duration = Duration(
      milliseconds:
          (cycleDistance / widget.scrollPixelsPerSecond * 1000)
              .round()
              .clamp(1000, 30000),
    );

    // Pause only at the starting position. Then move left continuously.
    while (mounted && version == _loopVersion && _isOverflowing) {
      await Future<void>.delayed(widget.startPause);
      if (!mounted || version != _loopVersion || !_isOverflowing) break;

      await _scrollController.animateTo(
        1,
        duration: duration,
        curve: Curves.linear,
      );
      if (!mounted || version != _loopVersion || !_isOverflowing) break;

      // The duplicate text is now at the exact starting position.
      // Resetting the offset is visually seamless; there is no reverse scroll.
      _scrollController.value = 0;
    }
  }

  @override
  void dispose() {
    _loopVersion++;
    _scrollController.dispose();
    super.dispose();
  }

  TextPainter _measureText(BuildContext context) {
    final style = TextStyle(
      fontSize: widget.fontSize,
      fontWeight: widget.fontWeight,
      height: 1.0,
    );
    return TextPainter(
      text: TextSpan(text: widget.text, style: style),
      maxLines: 1,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout(maxWidth: double.infinity);
  }

  Widget _rainbowCopy() {
    return AnimatedRainbowText(
      text: widget.text,
      fontSize: widget.fontSize,
      fontWeight: widget.fontWeight,
      animationDuration: widget.rainbowDuration,
    );
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 22,
      child: ClipRect(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final availableWidth = constraints.maxWidth;
            final painter = _measureText(context);
            // Reserve a generous glyph-safety allowance. The marquee copies below
            // render unconstrained at their natural text width, so the final glyph
            // is never squeezed by the viewport's width.
            final textWidth = painter.width + 12.0;
            final overflowing = textWidth > availableWidth;

            if (overflowing &&
                (!_isOverflowing ||
                    _textWidth != textWidth ||
                    _availableWidth != availableWidth)) {
              _loopVersion++;
              final version = _loopVersion;
              _isOverflowing = true;
              _textWidth = textWidth;
              _availableWidth = availableWidth;
              _scrollController
                ..stop()
                ..value = 0;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && version == _loopVersion && _isOverflowing) {
                  _runMarquee(version);
                }
              });
            } else if (!overflowing && _isOverflowing) {
              _loopVersion++;
              _isOverflowing = false;
              _scrollController
                ..stop()
                ..value = 0;
            }

            if (!overflowing) {
              return Align(
                alignment: widget.alignStart ? Alignment.centerLeft : Alignment.center,
                child: _rainbowCopy(),
              );
            }

            final cycleWidth = _textWidth + _gap;
            return SizedBox(
              height: 22,
              width: availableWidth,
              child: AnimatedBuilder(
                animation: _scrollController,
                builder: (context, child) {
                  final offset = cycleWidth * _scrollController.value;
                  return Transform.translate(
                    offset: Offset(-offset, 0),
                    child: SizedBox(
                      width: cycleWidth * 2,
                      height: 22,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: _textWidth,
                            child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              minWidth: 0,
                              maxWidth: double.infinity,
                              child: _rainbowCopy(),
                            ),
                          ),
                          const SizedBox(width: _gap),
                          SizedBox(
                            width: _textWidth,
                            child: OverflowBox(
                              alignment: Alignment.centerLeft,
                              minWidth: 0,
                              maxWidth: double.infinity,
                              child: _rainbowCopy(),
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            );
          },
        ),
      ),
    );
  }
}


class _MindoRoleMarqueeName extends StatefulWidget {
  final String name;
  final bool isOwner;
  final bool isAdmin;
  final double fontSize;
  final double height;
  const _MindoRoleMarqueeName({required this.name, this.isOwner = false, this.isAdmin = false, this.fontSize = 16, this.height = 23});
  @override
  State<_MindoRoleMarqueeName> createState() => _MindoRoleMarqueeNameState();
}

class _MindoRoleMarqueeNameState extends State<_MindoRoleMarqueeName> with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  double _overflow = 0;
  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this);
  }
  @override
  void didUpdateWidget(covariant _MindoRoleMarqueeName oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name) _controller.stop();
  }
  @override
  void dispose() { _controller.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    final style = TextStyle(color: Colors.white, fontSize: widget.fontSize, fontWeight: FontWeight.w900, shadows: const [Shadow(color: Color(0xFFFFC34D), blurRadius: 5)]);
    return LayoutBuilder(builder: (context, constraints) {
      final painter = TextPainter(text: TextSpan(text: widget.name, style: style), textDirection: TextDirection.ltr, maxLines: 1)..layout();
      _overflow = (painter.width - constraints.maxWidth).clamp(0.0, 10000.0);
      if (_overflow > 2) {
        final duration = Duration(milliseconds: ((_overflow + 45) * 42).round().clamp(1800, 12000));
        if (_controller.duration != duration || !_controller.isAnimating) {
          _controller.duration = duration;
          _controller.repeat();
        }
      } else if (_controller.isAnimating) { _controller.stop(); _controller.value = 0; }
      return SizedBox(height: widget.height, child: Row(children: [
        if (widget.isOwner) const Padding(padding: EdgeInsets.only(right: 3), child: Icon(Icons.workspace_premium_rounded, color: Color(0xFFFFD15B), size: 17)),
        if (widget.isAdmin) const Padding(padding: EdgeInsets.only(right: 3), child: Icon(Icons.admin_panel_settings_rounded, color: Color(0xFFCB8BFF), size: 17)),
        Expanded(child: ClipRect(child: AnimatedBuilder(animation: _controller, builder: (context, _) => Transform.translate(
          offset: Offset(-(_overflow + 28) * _controller.value, 0),
          child: SizedBox(width: painter.width,
            child: Text(widget.name, maxLines: 1, softWrap: false, overflow: TextOverflow.visible, style: style)),
        )))),
      ]));
    });
  }
}

class AnimatedRainbowText extends StatefulWidget {
  final String text;
  final double fontSize;
  final FontWeight fontWeight;
  final Duration animationDuration;
  final double? boxHeight;

  const AnimatedRainbowText({
    super.key,
    required this.text,
    required this.fontSize,
    required this.fontWeight,
    this.animationDuration = const Duration(seconds: 4),
    this.boxHeight,
  });

  @override
  State<AnimatedRainbowText> createState() =>
      _AnimatedRainbowTextState();
}

class _AnimatedRainbowTextState
    extends State<AnimatedRainbowText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: widget.animationDuration,
    )..repeat();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

@override
Widget build(BuildContext context) {
  return AnimatedBuilder(
    animation: _controller,
    builder: (context, child) {
      return ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) {
          final progress = _controller.value;
          return LinearGradient(
            begin: Alignment(-1 + 2 * progress, 0),
            end: Alignment(1 + 2 * progress, 0),
            colors: const [
              Color(0xFFFFD700),
              Color(0xFFFF69B4),
              Color(0xFF00E5FF),
              Color(0xFFFFD700),
            ],
          ).createShader(bounds);
        },
        child: SizedBox(
          height: widget.boxHeight ?? 20,
          child: Text(
            widget.text,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.clip,
            textHeightBehavior: const TextHeightBehavior(
              applyHeightToFirstAscent: false,
              applyHeightToLastDescent: false,
            ),
            style: TextStyle(
              fontSize: widget.fontSize,
              fontWeight: widget.fontWeight,
              height: 1.0,
              color: Colors.white,
            ),
          ),
        ),
      );
    },
  );
}
}


// ============================================================
// MINDO AGENCY UI (LOCAL DEMO WORKFLOW - BACKEND LATER)
// ============================================================

class AgencyDirectoryScreen extends StatefulWidget {
  const AgencyDirectoryScreen({super.key});

  @override
  State<AgencyDirectoryScreen> createState() => _AgencyDirectoryScreenState();
}

class _AgencyDirectoryScreenState extends State<AgencyDirectoryScreen> {
  static final List<Map<String, dynamic>> _agencies = [
    {'name': 'Agency Rio Star', 'uid': '123456', 'country': 'Angola', 'flag': '🇦🇴', 'members': 62, 'status': 'Approved', 'dp': null},
    {'name': 'Mindo Royal', 'uid': '234567', 'country': 'United Arab Emirates', 'flag': '🇦🇪', 'members': 48, 'status': 'Approved', 'dp': null},
    {'name': 'Pink Galaxy', 'uid': '345678', 'country': 'Pakistan', 'flag': '🇵🇰', 'members': 35, 'status': 'Approved', 'dp': null},
  ];
  final TextEditingController _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final visible = _agencies.where((a) {
      final q = _query.trim().toLowerCase();
      return a['status'] == 'Approved' &&
          (q.isEmpty || a['name'].toString().toLowerCase().contains(q) || a['uid'].toString().contains(q));
    }).toList();
    return Scaffold(
      backgroundColor: const Color(0xFFF3F2F7),
      appBar: AppBar(
        backgroundColor: Colors.white, elevation: 0,
        leading: IconButton(icon: const Icon(Icons.arrow_back, color: Color(0xFFFF1685)), onPressed: () => Navigator.pop(context)),
        centerTitle: true, title: const Text('Agency', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w700)),
      ),
      body: Stack(children: [
        Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 20, 18, 14),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(38), boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 12, offset: Offset(0, 4))]),
              child: Row(children: [
                const Icon(Icons.search, size: 28, color: Colors.black),
                const SizedBox(width: 10),
                Expanded(child: TextField(controller: _search, onChanged: (v) => setState(() => _query = v), decoration: const InputDecoration(border: InputBorder.none, hintText: 'Search By ID Or Nick', hintStyle: TextStyle(color: Colors.black87)))),
                ElevatedButton(onPressed: () => setState(() => _query = _search.text), style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFC66AF0), foregroundColor: Colors.white, shape: const StadiumBorder()), child: const Text('Search')),
              ]),
            ),
          ),
          Expanded(child: visible.isEmpty
              ? const Center(child: Text('No approved agencies found'))
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(14, 4, 14, 100),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, crossAxisSpacing: 14, mainAxisSpacing: 16, childAspectRatio: .83),
                  itemCount: visible.length,
                  itemBuilder: (context, index) {
                    final a = visible[index];
                    return InkWell(
                      borderRadius: BorderRadius.circular(16),
                      onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => AgencyPublicDetailScreen(agency: a))),
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 10, offset: Offset(0, 3))]),
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          Container(width: 104, height: 104, decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: const Color(0xFFFF1685), width: 3)), child: CircleAvatar(backgroundColor: const Color(0xFFF5E9FA), backgroundImage: a['dp'] is String ? FileImage(File(a['dp'])) : null, child: a['dp'] == null ? const Icon(Icons.business, size: 48, color: Color(0xFFC66AF0)) : null)),
                          const SizedBox(height: 14),
                          Text(a['name'], maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700), textAlign: TextAlign.center),
                          const SizedBox(height: 12),
                          Row(mainAxisAlignment: MainAxisAlignment.center, children: [Text(a['flag'], style: const TextStyle(fontSize: 22)), const SizedBox(width: 12), const Icon(Icons.person, color: Colors.grey, size: 22), const SizedBox(width: 5), Text('${a['members']}', style: const TextStyle(color: Colors.grey, fontSize: 16))]),
                        ]),
                      ),
                    );
                  },
                )),
        ]),
        Positioned(right: 24, bottom: 22, child: Column(children: [
          FloatingActionButton(onPressed: () async {
            final result = await Navigator.push<Map<String, dynamic>>(context, MaterialPageRoute(builder: (_) => const AgencyCreateScreen()));
            if (result != null && mounted) setState(() => _agencies.add(result));
          }, backgroundColor: const Color(0xFFC66AF0), child: const Icon(Icons.add, size: 34, color: Colors.white)),
          const SizedBox(height: 5), const Text('Create', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
        ])),
      ]),
    );
  }
}

class AgencyCreateScreen extends StatefulWidget {
  const AgencyCreateScreen({super.key});
  @override
  State<AgencyCreateScreen> createState() => _AgencyCreateScreenState();
}

class _AgencyCreateScreenState extends State<AgencyCreateScreen> {
  final _formKey = GlobalKey<FormState>();
  final _name = TextEditingController();
  final _phone = TextEditingController();
  final _address = TextEditingController();
  final _adminId = TextEditingController();
  final _picker = ImagePicker();
  String? _country;
  String? _agencyDp, _idFront, _idBack;
  bool _submitting = false;
  final List<String> _countries = const ['United Arab Emirates', 'Pakistan', 'India', 'Bangladesh', 'Angola', 'Saudi Arabia', 'United States', 'United Kingdom', 'Indonesia', 'Philippines'];

  Future<void> _pick(String type) async {
    final image = await _picker.pickImage(source: ImageSource.gallery, imageQuality: 82);
    if (image == null) return;
    setState(() { if (type == 'dp') _agencyDp = image.path; if (type == 'front') _idFront = image.path; if (type == 'back') _idBack = image.path; });
  }

  Widget _uploadBox(String label, String? path, VoidCallback onTap, {double height = 112}) => InkWell(
    onTap: onTap,
    child: Container(height: height, decoration: BoxDecoration(color: const Color(0xFFFFFDF5), border: Border.all(color: const Color(0xFFE5E0D5), style: BorderStyle.solid), borderRadius: BorderRadius.circular(12)),
      child: path == null ? Column(mainAxisAlignment: MainAxisAlignment.center, children: [const Icon(Icons.camera_alt, size: 48, color: Colors.black), const SizedBox(height: 5), Text(label, style: const TextStyle(color: Colors.grey))]) : ClipRRect(borderRadius: BorderRadius.circular(11), child: Image.file(File(path), fit: BoxFit.cover, width: double.infinity)),
    ),
  );

  InputDecoration _decoration(String hint) => InputDecoration(hintText: hint, filled: true, fillColor: Colors.white, contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 19), border: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none), enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(14), borderSide: BorderSide.none));
  Widget _section(String title, String subtitle) => Padding(padding: const EdgeInsets.only(top: 30, bottom: 12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text(title, style: const TextStyle(fontSize: 21, fontWeight: FontWeight.w700)), const SizedBox(height: 5), Text(subtitle, style: const TextStyle(fontSize: 15))]));

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_agencyDp == null || _idFront == null || _idBack == null || _country == null) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Agency DP, country aur ID ke front/back images upload karein'))); return;
    }
    setState(() => _submitting = true);
    final result = {'name': _name.text.trim(), 'uid': DateTime.now().millisecondsSinceEpoch.toString().substring(7), 'country': _country!, 'flag': '🌐', 'members': 1, 'status': 'Pending', 'dp': _agencyDp, 'phone': _phone.text.trim(), 'address': _address.text.trim(), 'adminId': _adminId.text.trim(), 'idFront': _idFront, 'idBack': _idBack};
    if (!mounted) return;
    setState(() => _submitting = false);
    Navigator.pop(context, result);
  }

  @override
  void dispose() { _name.dispose(); _phone.dispose(); _address.dispose(); _adminId.dispose(); super.dispose(); }

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: const Color(0xFFF3F2F7),
    appBar: AppBar(backgroundColor: Colors.white, elevation: 0, leading: IconButton(icon: const Icon(Icons.arrow_back, color: Color(0xFFFF1685)), onPressed: () => Navigator.pop(context)), centerTitle: true, title: const Text('Agency', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w700))),
    body: Form(key: _formKey, child: ListView(padding: const EdgeInsets.fromLTRB(18, 22, 18, 30), children: [
      Center(child: SizedBox(width: 150, child: _uploadBox('+ Upload', _agencyDp, () => _pick('dp'), height: 150))),
      _section('＊Agency name and country', 'Cannot be modified once created'),
      TextFormField(controller: _name, maxLength: 20, decoration: _decoration('No more than 20 characters').copyWith(counterText: ''), validator: (v) => v == null || v.trim().isEmpty ? 'Agency name required' : null),
      const SizedBox(height: 12),
      DropdownButtonFormField<String>(value: _country, decoration: _decoration('Chose a country'), items: _countries.map((c) => DropdownMenuItem(value: c, child: Text(c))).toList(), onChanged: (v) => setState(() => _country = v), validator: (v) => v == null ? 'Country select karein' : null),
      _section('＊ID Information', 'Please upload real and valid information'),
      Row(children: [Expanded(child: Column(children: [_uploadBox('ID Front', _idFront, () => _pick('front')), const SizedBox(height: 8), const Text('ID Front', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600))])), const SizedBox(width: 16), Expanded(child: Column(children: [_uploadBox('ID Back', _idBack, () => _pick('back')), const SizedBox(height: 8), const Text('ID Back', style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600))]))]),
      _section('Phone and Address', 'Cannot be modified once created'),
      TextFormField(controller: _phone, keyboardType: TextInputType.phone, decoration: _decoration('Phone Number'), validator: (v) => v == null || v.trim().isEmpty ? 'Phone number required' : null),
      const SizedBox(height: 12),
      TextFormField(controller: _address, maxLines: 2, decoration: _decoration('Address'), validator: (v) => v == null || v.trim().isEmpty ? 'Address required' : null),
      _section('Admin ID (Optional)', 'You can leave this field empty'),
      TextFormField(controller: _adminId, decoration: _decoration('Admin ID')),
      const SizedBox(height: 25),
      Center(child: ElevatedButton(onPressed: _submitting ? null : _submit, style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFC66AF0), foregroundColor: Colors.white, padding: const EdgeInsets.symmetric(horizontal: 38, vertical: 17), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))), child: Text(_submitting ? 'Please wait...' : 'Submit Review', style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600)))),
    ])),
  );
}

class AgencyOwnerDashboardScreen extends StatelessWidget {
  final Map<String, dynamic> agency;
  const AgencyOwnerDashboardScreen({super.key, required this.agency});

  @override
  Widget build(BuildContext context) {
    final pending = agency['status'] == 'Pending';
    final items = ['Member Request', 'Member Income', 'Member Invite', 'Member active days', 'Agency data query', 'Agency Leave Request'];
    final icons = [Icons.mark_email_unread, Icons.monetization_on, Icons.person_add_alt_1, Icons.calendar_month, Icons.storage, Icons.logout];
    return Scaffold(
      backgroundColor: const Color(0xFFF3F2F7),
      appBar: AppBar(backgroundColor: Colors.white, elevation: 0, leading: IconButton(icon: const Icon(Icons.arrow_back, color: Color(0xFFFF1685)), onPressed: () => Navigator.pop(context)), centerTitle: true, title: const Text('Agency', style: TextStyle(color: Colors.black, fontWeight: FontWeight.w700))),
      body: pending ? Center(child: Container(margin: const EdgeInsets.all(24), padding: const EdgeInsets.all(24), decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18)), child: const Column(mainAxisSize: MainAxisSize.min, children: [Icon(Icons.hourglass_top, color: Color(0xFFC66AF0), size: 54), SizedBox(height: 12), Text('Agency Under Review', style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold)), SizedBox(height: 8), Text('Your agency has been submitted. The dashboard will be available after main admin approval.', textAlign: TextAlign.center)])))
      : ListView(children: [
        Container(padding: const EdgeInsets.fromLTRB(20, 20, 20, 28), decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFFFF5AA5), Color(0xFFFF0080)]), borderRadius: BorderRadius.vertical(bottom: Radius.circular(34))), child: Column(children: [
          Row(children: [CircleAvatar(radius: 29, backgroundColor: Colors.white, backgroundImage: agency['dp'] is String ? FileImage(File(agency['dp'])) : null, child: agency['dp'] == null ? const Icon(Icons.business, color: Color(0xFFC66AF0)) : null), const SizedBox(width: 12), Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Text('Name: ${agency['name']}', style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold)), Text('ID: ${agency['uid']}', style: const TextStyle(color: Colors.white, fontSize: 17))]))]),
          const SizedBox(height: 18), Container(width: double.infinity, padding: const EdgeInsets.all(18), decoration: BoxDecoration(border: Border.all(color: Colors.white54), borderRadius: BorderRadius.circular(16), color: Colors.white.withOpacity(.08)), child: Column(children: [const Text('Balance', style: TextStyle(color: Colors.white, fontSize: 22)), const SizedBox(height: 8), const Text('0.00 USD', style: TextStyle(color: Colors.white, fontSize: 34, fontWeight: FontWeight.bold)), const SizedBox(height: 16), Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: const [Column(children: [Text('Total Coins', style: TextStyle(color: Colors.white)), Text('0', style: TextStyle(color: Colors.white, fontSize: 27, fontWeight: FontWeight.bold))]), Column(children: [Text('Members', style: TextStyle(color: Colors.white)), Text('1', style: TextStyle(color: Colors.white, fontSize: 27, fontWeight: FontWeight.bold))])])]))
        ])),
        const SizedBox(height: 8),
        ...List.generate(items.length, (i) => ListTile(tileColor: Colors.white, contentPadding: const EdgeInsets.symmetric(horizontal: 22, vertical: 12), leading: i == 1 ? Image.asset('assets/mindo_coin.png', width: 31, height: 31, fit: BoxFit.contain) : Icon(icons[i], color: const Color(0xFFC66AF0), size: 31), title: Text(items[i], style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)), trailing: const Icon(Icons.chevron_right, color: Color(0xFFFF1685), size: 32), onTap: () {
          final Widget page = switch (i) {
            0 => AgencyMemberRequestsScreen(agency: agency),
            1 => AgencyMemberIncomeScreen(agency: agency),
            2 => AgencyMemberInviteScreen(agency: agency),
            3 => AgencyActiveDaysScreen(agency: agency),
            4 => AgencyDataQueryScreen(agency: agency),
            _ => AgencyLeaveRequestsScreen(agency: agency),
          };
          Navigator.push(context, MaterialPageRoute(builder: (_) => page));
        })),
      ]),
    );
  }
}

// Agency dashboard sub-screens. Local demo UI only; backend integration later.
const Color _agencyPink = Color(0xFFFF1685);
const Color _agencyPurple = Color(0xFFC66AF0);
const Color _agencyBg = Color(0xFFF3F2F7);
PreferredSizeWidget _agencyBar(BuildContext c, String title) => AppBar(
  backgroundColor: Colors.white, elevation: 0, centerTitle: true,
  leading: IconButton(icon: const Icon(Icons.arrow_back, color: _agencyPink), onPressed: () => Navigator.pop(c)),
  title: Text(title, style: const TextStyle(color: Colors.black, fontWeight: FontWeight.w700)),
);
Widget _agencyBtn(String label, VoidCallback tap) => ElevatedButton(
  onPressed: tap, style: ElevatedButton.styleFrom(backgroundColor: _agencyPurple, foregroundColor: Colors.white, shape: const StadiumBorder()), child: Text(label));
void _agencyToast(BuildContext c, String text) => ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(text)));

class AgencyMemberRequestsScreen extends StatefulWidget {
  final Map<String,dynamic> agency; const AgencyMemberRequestsScreen({super.key,required this.agency});
  @override State<AgencyMemberRequestsScreen> createState()=>_AgencyMemberRequestsScreenState();
}
class _AgencyMemberRequestsScreenState extends State<AgencyMemberRequestsScreen>{
  final rows=List.generate(5,(i)=>{'name':['Hori ♛','Mindo Star','Royal Host','Luna','Ayesha'][i],'id':['179121','284512','391820','451209','562310'][i]});
  void decide(int i,bool accept){setState(()=>rows.removeAt(i));_agencyToast(context,accept?'Member request accepted (demo).':'Member request rejected (demo).');}
  @override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Member Requests'),body:ListView.builder(itemCount:rows.length,itemBuilder:(c,i){final r=rows[i];return Container(color:Colors.white,margin:const EdgeInsets.only(bottom:8),padding:const EdgeInsets.all(14),child:Row(children:[const CircleAvatar(radius:30,child:Icon(Icons.person)),const SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(r['name']!,style:const TextStyle(fontSize:18)),Text('ID: ${r['id']}')])),_agencyBtn('Agree',()=>decide(i,true)),IconButton(onPressed:()=>decide(i,false),icon:const Icon(Icons.close,color:_agencyPink,size:30))]));}));
}

class AgencyMemberIncomeScreen extends StatefulWidget {
 final Map<String,dynamic> agency; const AgencyMemberIncomeScreen({super.key,required this.agency});
 @override State<AgencyMemberIncomeScreen> createState()=>_AgencyMemberIncomeScreenState();
}
class _AgencyMemberIncomeScreenState extends State<AgencyMemberIncomeScreen>{
 String month='2026-10',duration='Monthly';
 final rows=List.generate(10,(i)=>{'name':['Hori ♛','Mindo Star','Royal Host','Luna'][i%4],'id':['179121','284512','391820','451209'][i%4],'coins':['2292.3','18500','76400','125000'][i%4],'salary':['0.00','12.00','35.00','50.00'][i%4],'commission':['0.00','1.20','3.50','5.00'][i%4]});
 @override Widget build(BuildContext c){final total=rows.fold<double>(0,(v,r)=>v+(double.tryParse(r['coins']!)??0));return Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Member Income'),body:Column(children:[Container(width:double.infinity,padding:const EdgeInsets.all(18),decoration:const BoxDecoration(gradient:LinearGradient(colors:[Color(0xFFFF5AA5),Color(0xFFFF0080)]),borderRadius:BorderRadius.vertical(bottom:Radius.circular(30))),child:Column(children:[DropdownButton<String>(value:month,dropdownColor:_agencyPurple,underline:const SizedBox(),items:List.generate(6,(i){final d=DateTime(2026,10-i);final v='${d.year}-${d.month.toString().padLeft(2,'0')}';return DropdownMenuItem(value:v,child:Text(v,style:const TextStyle(color:Colors.white)));}),onChanged:(v)=>setState(()=>month=v!)),Row(children:[Expanded(child:_metric('Monthly Coins',total.toStringAsFixed(2))),Container(width:1,height:55,color:Colors.white54),Expanded(child:_metric('Estimated Salary','\$50.00'))]),const SizedBox(height:12),Chip(label:Text('Target Duration: $duration'),backgroundColor:Colors.white),const Text('Target duration and salary rules are controlled by Main Admin',style:TextStyle(color:Colors.white70,fontSize:11))])),Container(color:Colors.white,padding:const EdgeInsets.symmetric(vertical:14,horizontal:3),child:const Row(children:[Expanded(flex:3,child:Text('HOST',textAlign:TextAlign.center,style:TextStyle(fontWeight:FontWeight.bold))),Expanded(flex:2,child:Text('TOTAL COINS',textAlign:TextAlign.center,style:TextStyle(fontWeight:FontWeight.bold,fontSize:11))),Expanded(child:Text('SALARY',textAlign:TextAlign.center,style:TextStyle(fontWeight:FontWeight.bold,fontSize:11))),Expanded(child:Text('COMMISSION',textAlign:TextAlign.center,style:TextStyle(fontWeight:FontWeight.bold,fontSize:10)))])),Expanded(child:ListView.builder(itemCount:rows.length,itemBuilder:(c,i){final r=rows[i];return Container(color:i.isEven?const Color(0xFFE5E5E5):Colors.white,padding:const EdgeInsets.symmetric(vertical:13,horizontal:4),child:Row(children:[Expanded(flex:3,child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(r['name']!),Text('ID: ${r['id']}') ])),Expanded(flex:2,child:Text(r['coins']!,textAlign:TextAlign.center)),Expanded(child:Text('\$${r['salary']}',textAlign:TextAlign.center)),Expanded(child:Text('\$${r['commission']}',textAlign:TextAlign.center))]));}))]));}
 Widget _metric(String t,String v)=>Column(children:[Text(t,textAlign:TextAlign.center,style:const TextStyle(color:Colors.white,fontSize:17)),Text(v,style:const TextStyle(color:Colors.white,fontSize:22,fontWeight:FontWeight.bold))]);
}

class AgencyMemberInviteScreen extends StatefulWidget {final Map<String,dynamic> agency;const AgencyMemberInviteScreen({super.key,required this.agency});@override State<AgencyMemberInviteScreen> createState()=>_AgencyMemberInviteScreenState();}
class _AgencyMemberInviteScreenState extends State<AgencyMemberInviteScreen>{final id=TextEditingController();bool found=false;@override void dispose(){id.dispose();super.dispose();}@override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Member Invite'),body:Padding(padding:const EdgeInsets.all(20),child:Column(children:[TextField(controller:id,keyboardType:TextInputType.number,decoration:InputDecoration(prefixIcon:const Icon(Icons.search),hintText:'Search by User ID',filled:true,fillColor:Colors.white,border:OutlineInputBorder(borderRadius:BorderRadius.circular(30),borderSide:BorderSide.none))),const SizedBox(height:14),SizedBox(width:double.infinity,child:_agencyBtn('Search',(){setState(()=>found=id.text.trim().isNotEmpty);if(!found)_agencyToast(c,'User ID enter karein.');})),if(found)...[const SizedBox(height:24),Container(color:Colors.white,padding:const EdgeInsets.all(18),child:Row(children:[const CircleAvatar(child:Icon(Icons.person)),const SizedBox(width:12),Expanded(child:Text('User ID: ${id.text}\nDemo User',style:const TextStyle(fontSize:17)))])),const SizedBox(height:16),SizedBox(width:double.infinity,child:_agencyBtn('Send Invitation',()=>_agencyToast(c,'Invitation sent. Default validity 24 hours; Main Admin can change expiry.')))] ])));}

class AgencyActiveDaysScreen extends StatefulWidget {final Map<String,dynamic> agency;const AgencyActiveDaysScreen({super.key,required this.agency});@override State<AgencyActiveDaysScreen> createState()=>_AgencyActiveDaysScreenState();}
class _AgencyActiveDaysScreenState extends State<AgencyActiveDaysScreen>{String range='This Week';final rows=List.generate(12,(i)=>{'name':['Hori ♛','Mindo Star','Royal Host'][i%3],'id':['179121','284512','391820'][i%3],'days':'${i%6+1}','time':['05H21M','12H40M','02H15M'][i%3]});@override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Member Active Days'),body:Column(children:[Container(color:_agencyPink,padding:const EdgeInsets.all(15),alignment:Alignment.centerRight,child:DropdownButton<String>(value:range,underline:const SizedBox(),dropdownColor:_agencyPurple,items:['Today','This Week','This Month','Last 7 Days','Last 30 Days'].map((v)=>DropdownMenuItem(value:v,child:Text(v,style:const TextStyle(color:Colors.white)))).toList(),onChanged:(v)=>setState(()=>range=v!))),Container(color:Colors.white,padding:const EdgeInsets.all(15),child:const Row(children:[Expanded(child:Text('Anchor',textAlign:TextAlign.center)),Expanded(child:Text('Valid Days',textAlign:TextAlign.center)),Expanded(child:Text('Valid Time',textAlign:TextAlign.center))])),Expanded(child:ListView.builder(itemCount:rows.length,itemBuilder:(c,i){final r=rows[i];return Container(color:i.isEven?const Color(0xFFC8C8C8):Colors.white,padding:const EdgeInsets.all(14),child:Row(children:[Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(r['name']!),Text('ID: ${r['id']}')])),Expanded(child:Text(r['days']!,textAlign:TextAlign.center)),Expanded(child:Text(r['time']!,textAlign:TextAlign.center))]));}))]));}

class AgencyDataQueryScreen extends StatefulWidget {final Map<String,dynamic> agency;const AgencyDataQueryScreen({super.key,required this.agency});@override State<AgencyDataQueryScreen> createState()=>_AgencyDataQueryScreenState();}
class _AgencyDataQueryScreenState extends State<AgencyDataQueryScreen>{DateTime? start,end;bool show=false;Future<void> pick(bool first)async{final now=DateTime.now();final d=await showDatePicker(context:context,initialDate:first?(start??now):(end??now),firstDate:DateTime(now.year,now.month-2,1),lastDate:now);if(d!=null)setState((){if(first)start=d;else end=d;show=false;});}@override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Agency Database'),body:ListView(children:[Container(color:Colors.white,padding:const EdgeInsets.all(20),child:Column(children:[Container(width:double.infinity,padding:const EdgeInsets.all(18),decoration:BoxDecoration(color:const Color(0xFF00D8D0),borderRadius:BorderRadius.circular(8)),child:const Text('Only the data of the past two months can be queried',textAlign:TextAlign.center,style:TextStyle(fontSize:17))),const SizedBox(height:25),_date('Time of Start',start,()=>pick(true)),const SizedBox(height:15),_date('End Time',end,()=>pick(false)),const SizedBox(height:20),_agencyBtn('Get Data',(){if(start==null||end==null||end!.isBefore(start!)){_agencyToast(c,'Please select a valid date range.');return;}if(start!.isBefore(DateTime.now().subtract(const Duration(days:62)))){_agencyToast(c,'Only last two months are available to agency owners.');return;}setState(()=>show=true);})])),if(show)Container(color:Colors.white,margin:const EdgeInsets.only(top:24),padding:const EdgeInsets.all(20),child:Column(children:[const Text('Search Results',style:TextStyle(fontSize:24,fontWeight:FontWeight.bold)),const Text('13347.5',style:TextStyle(fontSize:30,fontWeight:FontWeight.bold)),const Text('Coins'),const Divider(),...List.generate(5,(i)=>ListTile(title:Text(['Hori ♛','Mindo Star','Royal Host','Luna','Ayesha'][i]),subtitle:Text('ID: ${179121+i}'),trailing:Text(['2292.3','3100','2750','2900','2305.2'][i])))]))]));}
Widget _date(String label,DateTime? d,VoidCallback tap)=>Row(children:[Expanded(child:Text(label,style:const TextStyle(fontSize:17))),InkWell(onTap:tap,child:Container(width:185,padding:const EdgeInsets.all(14),decoration:BoxDecoration(color:_agencyBg,borderRadius:BorderRadius.circular(28)),child:Text(d==null?'Select date':'${d.year}-${d.month.toString().padLeft(2,'0')}-${d.day.toString().padLeft(2,'0')}')))]);

class AgencyLeaveRequestsScreen extends StatefulWidget {final Map<String,dynamic> agency;const AgencyLeaveRequestsScreen({super.key,required this.agency});@override State<AgencyLeaveRequestsScreen> createState()=>_AgencyLeaveRequestsScreenState();}
class _AgencyLeaveRequestsScreenState extends State<AgencyLeaveRequestsScreen>{final rows=List.generate(5,(i)=>{'name':['Hori ♛','Mindo Star','Royal Host','Luna','Ayesha'][i],'id':['179121','284512','391820','451209','562310'][i]});void decide(int i,bool ok){setState(()=>rows.removeAt(i));_agencyToast(context,ok?'Agency leave approved (demo).':'Agency leave rejected (demo).');}@override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Member Leave Requests'),body:ListView.builder(itemCount:rows.length,itemBuilder:(c,i){final r=rows[i];return Container(color:Colors.white,margin:const EdgeInsets.only(bottom:8),padding:const EdgeInsets.all(14),child:Row(children:[const CircleAvatar(radius:30,child:Icon(Icons.person)),const SizedBox(width:12),Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[Text(r['name']!,style:const TextStyle(fontSize:18)),Text('ID: ${r['id']}')])),_agencyBtn('Agree',()=>decide(i,true)),IconButton(onPressed:()=>decide(i,false),icon:const Icon(Icons.close,color:_agencyPink,size:30))]));}));}


class AgencyPublicDetailScreen extends StatelessWidget {
  final Map<String,dynamic> agency;
  const AgencyPublicDetailScreen({super.key,required this.agency});
  @override Widget build(BuildContext c)=>Scaffold(backgroundColor:_agencyBg,appBar:_agencyBar(c,'Agency'),body:Center(child:Container(margin:const EdgeInsets.all(24),padding:const EdgeInsets.all(24),decoration:BoxDecoration(color:Colors.white,borderRadius:BorderRadius.circular(22),boxShadow:const [BoxShadow(color:Color(0x22000000),blurRadius:12)]),child:Column(mainAxisSize:MainAxisSize.min,children:[CircleAvatar(radius: 60,backgroundColor:const Color(0xFFFCE3F1),backgroundImage:agency['dp'] is String?FileImage(File(agency['dp'])):null,child:agency['dp']==null?const Icon(Icons.business,size:55,color:_agencyPurple):null),const SizedBox(height:18),Text('${agency['name']}',style:const TextStyle(fontSize:24,fontWeight:FontWeight.bold)),const SizedBox(height:8),Text('${agency['flag']??'🌐'}  ${agency['country']}'),Text('Agency ID: ${agency['uid']}'),Text('Members: ${agency['members']}'),const SizedBox(height:24),SizedBox(width:double.infinity,child:_agencyBtn('Join',()=>_agencyToast(c,'Joining request sent to agency owner. Pending requests expire after the Main Admin configured duration (default 24 hours).'))),const SizedBox(height:8),const Text('One account can join only one agency.',style:TextStyle(color:Colors.grey))]))));
}


// ============================================================
// MINDO VIP CENTER + VIP DETAILS
// Flutter-rendered UI. VIP artwork/effects are intended to be
// loaded from the Main Admin-managed asset API in the backend phase.
// No bundled VIP PNG/GIF assets are required for these screens.
// ============================================================

const Color _mindoVipBg = Color(0xFF100B20);
const Color _mindoVipPanel = Color(0xFF21152F);
const Color _mindoVipGold = Color(0xFFFFD36A);
const Color _mindoVipMuted = Color(0xFFB9AFC5);

const List<List<Color>> _mindoVipGradients = [
  [Color(0xFF16C9E8), Color(0xFF075A9D)],
  [Color(0xFFFFB02E), Color(0xFF9D1B18)],
  [Color(0xFF38D66B), Color(0xFF075D39)],
  [Color(0xFF54A8FF), Color(0xFF1739A5)],
  [Color(0xFFFFD36A), Color(0xFF9E4215)],
  [Color(0xFFE45CFF), Color(0xFF651A9C)],
  [Color(0xFFFF7542), Color(0xFF9C171D)],
  [Color(0xFFFFD36A), Color(0xFF4A1724)],
];

class MindoVipCenterScreen extends StatelessWidget {
  final String token;
  const MindoVipCenterScreen({super.key, required this.token});

  void _openVip(BuildContext context, int level) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => MindoVipDetailsScreen(token: token, initialLevel: level),
      ),
    );
  }

  Widget _vipTile(BuildContext context, int level, {bool featured = false}) {
    final colors = _mindoVipGradients[level - 1];
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(featured ? 28 : 20),
        onTap: () => _openVip(context, level),
        child: Container(
          padding: EdgeInsets.all(featured ? 16 : 10),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [colors[0].withOpacity(.32), colors[1].withOpacity(.88)],
            ),
            borderRadius: BorderRadius.circular(featured ? 28 : 20),
            border: Border.all(color: _mindoVipGold.withOpacity(featured ? .95 : .65), width: featured ? 2.2 : 1.2),
            boxShadow: [
              BoxShadow(color: colors[0].withOpacity(.25), blurRadius: featured ? 22 : 12, spreadRadius: 1),
              BoxShadow(color: Colors.black.withOpacity(.25), blurRadius: 10, offset: const Offset(0, 5)),
            ],
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.workspace_premium_rounded, size: featured ? 64 : 42, color: _mindoVipGold),
              SizedBox(height: featured ? 8 : 5),
              Text('VIP $level', style: TextStyle(color: Colors.white, fontSize: featured ? 23 : 16, fontWeight: FontWeight.w900, letterSpacing: 1)),
              if (featured) ...[
                const SizedBox(height: 5),
                const Text('SELECT VIP LEVEL', style: TextStyle(color: Colors.white70, fontSize: 10, letterSpacing: 1.5, fontWeight: FontWeight.bold)),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _mindoVipBg,
      appBar: AppBar(
        backgroundColor: _mindoVipBg,
        foregroundColor: _mindoVipGold,
        elevation: 0,
        centerTitle: true,
        title: const Text('VIP CENTER', style: TextStyle(color: _mindoVipGold, fontWeight: FontWeight.w900, letterSpacing: 2)),
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF291632), Color(0xFF100B20), Color(0xFF250D28)]),
        ),
        child: SafeArea(
          top: false,
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 26),
            child: Column(
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  decoration: BoxDecoration(color: _mindoVipPanel.withOpacity(.8), borderRadius: BorderRadius.circular(18), border: Border.all(color: _mindoVipGold.withOpacity(.4))),
                  child: const Text('CHOOSE YOUR VIP LEVEL', textAlign: TextAlign.center, style: TextStyle(color: _mindoVipGold, fontSize: 13, fontWeight: FontWeight.bold, letterSpacing: 2)),
                ),
                const SizedBox(height: 18),
                GridView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: 8,
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 2, mainAxisSpacing: 13, crossAxisSpacing: 13, childAspectRatio: 1.08),
                  itemBuilder: (context, index) => _vipTile(context, index + 1, featured: index == 4),
                ),
                const SizedBox(height: 20),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 17, horizontal: 12),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(colors: [Color(0xFF3A1A39), Color(0xFF170E25), Color(0xFF3A1A39)]),
                    borderRadius: BorderRadius.circular(30),
                    border: Border.all(color: _mindoVipGold, width: 1.5),
                    boxShadow: [BoxShadow(color: _mindoVipGold.withOpacity(.18), blurRadius: 18)],
                  ),
                  child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.diamond_rounded, color: _mindoVipGold),
                    SizedBox(width: 9),
                    Flexible(child: Text('VERY IMPORTANT PERSON', textAlign: TextAlign.center, style: TextStyle(color: _mindoVipGold, fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: 1))),
                    SizedBox(width: 9),
                    Icon(Icons.diamond_rounded, color: _mindoVipGold),
                  ]),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class MindoVipDetailsScreen extends StatefulWidget {
  final String token;
  final int initialLevel;
  const MindoVipDetailsScreen({super.key, required this.token, this.initialLevel = 1});
  @override
  State<MindoVipDetailsScreen> createState() => _MindoVipDetailsScreenState();
}

class _MindoVipDetailsScreenState extends State<MindoVipDetailsScreen> {
  late int selectedLevel;

  static const List<Map<String, dynamic>> benefits = [
    {'title': 'VIP Identity', 'subtitle': 'VIP exclusive badge', 'icon': Icons.workspace_premium_rounded},
    {'title': 'Exclusive Headwear', 'subtitle': 'Exclusive headwear', 'icon': Icons.auto_awesome_rounded},
    {'title': 'Entry Effects', 'subtitle': 'Member entry special effect', 'icon': Icons.login_rounded},
    {'title': 'Mic Sound Wave', 'subtitle': 'Exclusive mic sound', 'icon': Icons.graphic_eq_rounded},
    {'title': 'Exclusive Bubbles', 'subtitle': 'Cool speech bubbles', 'icon': Icons.chat_bubble_rounded},
    {'title': 'Room Card', 'subtitle': 'Unique room information card', 'icon': Icons.badge_rounded},
  ];

  @override
  void initState() {
    super.initState();
    selectedLevel = widget.initialLevel.clamp(1, 8).toInt();
  }

  void _message(String value) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(value)));
  }

  @override
  Widget build(BuildContext context) {
    final colors = _mindoVipGradients[selectedLevel - 1];
    return Scaffold(
      backgroundColor: _mindoVipBg,
      appBar: AppBar(backgroundColor: _mindoVipBg, foregroundColor: Colors.white, elevation: 0, centerTitle: true, title: const Text('VIP', style: TextStyle(fontWeight: FontWeight.w700))),
      body: Column(
        children: [
          SizedBox(
            height: 52,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: 8,
              separatorBuilder: (_, __) => const SizedBox(width: 22),
              itemBuilder: (context, index) {
                final level = index + 1;
                final active = selectedLevel == level;
                return GestureDetector(
                  onTap: () => setState(() => selectedLevel = level),
                  child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Text('VIP$level', style: TextStyle(color: active ? _mindoVipGold : _mindoVipMuted, fontSize: 15, fontWeight: active ? FontWeight.w900 : FontWeight.w600)),
                    const SizedBox(height: 5),
                    AnimatedContainer(duration: const Duration(milliseconds: 180), width: active ? 24 : 0, height: 3, decoration: BoxDecoration(color: _mindoVipGold, borderRadius: BorderRadius.circular(4))),
                  ]),
                );
              },
            ),
          ),
          Expanded(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
              child: Column(
                children: [
                  Container(
                    width: 164,
                    height: 164,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [colors[0].withOpacity(.9), colors[1]]),
                      border: Border.all(color: _mindoVipGold, width: 3),
                      boxShadow: [BoxShadow(color: colors[0].withOpacity(.35), blurRadius: 24, spreadRadius: 2)],
                    ),
                    child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.shield_rounded, size: 78, color: _mindoVipGold),
                      Text('VIP $selectedLevel', style: const TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w900)),
                    ]),
                  ),
                  const SizedBox(height: 24),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    decoration: BoxDecoration(gradient: LinearGradient(colors: [colors[1], colors[0], colors[1]]), borderRadius: BorderRadius.circular(18), border: Border.all(color: _mindoVipGold, width: 1.2)),
                    child: const Text('IDENTIFICATION (6/6)', textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, letterSpacing: 1.2)),
                  ),
                  const SizedBox(height: 17),
                  GridView.builder(
                    shrinkWrap: true,
                    physics: const NeverScrollableScrollPhysics(),
                    itemCount: benefits.length,
                    gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 3, mainAxisSpacing: 12, crossAxisSpacing: 10, childAspectRatio: .78),
                    itemBuilder: (context, index) {
                      final item = benefits[index];
                      return Container(
                        padding: const EdgeInsets.fromLTRB(7, 12, 7, 9),
                        decoration: BoxDecoration(color: _mindoVipPanel, borderRadius: BorderRadius.circular(14), border: Border.all(color: _mindoVipGold.withOpacity(.22))),
                        child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                          Container(width: 58, height: 58, decoration: BoxDecoration(shape: BoxShape.circle, gradient: LinearGradient(colors: [colors[0].withOpacity(.8), colors[1]]), border: Border.all(color: _mindoVipGold.withOpacity(.8))), child: Icon(item['icon'] as IconData, color: Colors.white, size: 30)),
                          const SizedBox(height: 9),
                          Text(item['title'] as String, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: _mindoVipGold, fontSize: 11, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 4),
                          Text(item['subtitle'] as String, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(color: _mindoVipMuted, fontSize: 9)),
                        ]),
                      );
                    },
                  ),
                  const SizedBox(height: 18),
                  Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    const Icon(Icons.auto_awesome, color: _mindoVipGold, size: 17),
                    const SizedBox(width: 8),
                    Text('Exclusive privilege', style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                    const SizedBox(width: 8),
                    const Icon(Icons.auto_awesome, color: _mindoVipGold, size: 17),
                  ]),
                  const SizedBox(height: 12),
                  Container(width: double.infinity, padding: const EdgeInsets.all(14), decoration: BoxDecoration(color: _mindoVipPanel, borderRadius: BorderRadius.circular(15), border: Border.all(color: _mindoVipGold.withOpacity(.35))), child: const Column(children: [Text('Price: Set by Main Admin', style: TextStyle(color: _mindoVipGold, fontWeight: FontWeight.bold)), SizedBox(height: 5), Text('Validity: Set by Main Admin', style: TextStyle(color: _mindoVipMuted, fontSize: 12))])),
                ],
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Container(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
              decoration: BoxDecoration(color: const Color(0xFF1A1126), border: Border(top: BorderSide(color: _mindoVipGold.withOpacity(.25)))),
              child: SizedBox(width: double.infinity, height: 50, child: ElevatedButton(
                onPressed: () => _message('VIP purchase will be enabled after Main Admin pricing and secure wallet integration are connected.'),
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFF4C98D), foregroundColor: const Color(0xFF392017), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28))),
                child: const Text('ACTIVATE', style: TextStyle(fontWeight: FontWeight.w900, letterSpacing: 1)),
              )),
            ),
          ),
        ],
      ),
    );
  }
}


// ============================================================
// ROOM MEMBERS SCREEN
// Shows the currently occupied seats using the existing members API.
// ============================================================


const List<LinearGradient> _mindoThemeGradients = <LinearGradient>[
  LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF02040C), Color(0xFF071A2B), Color(0xFF02040C)],
  ),
  LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF19052E), Color(0xFF4B126B), Color(0xFF090514)],
  ),
  LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [Color(0xFF071A36), Color(0xFF174A68), Color(0xFF050A18)],
  ),
  LinearGradient(
    begin: Alignment.topLeft,
    end: Alignment.bottomRight,
    colors: [Color(0xFF301006), Color(0xFF8A4211), Color(0xFF160707)],
  ),
];

class MindoRoomThemeScreen extends StatefulWidget {
  final String token;
  final int selectedMindoTheme;
  final ValueChanged<int> onApplyMindoTheme;
  final void Function(String id, String url) onApplyRemoteTheme;
  const MindoRoomThemeScreen({super.key, required this.token, required this.selectedMindoTheme, required this.onApplyMindoTheme, required this.onApplyRemoteTheme});
  @override State<MindoRoomThemeScreen> createState() => _MindoRoomThemeScreenState();
}

class _MindoRoomThemeScreenState extends State<MindoRoomThemeScreen> {
  late int _selectedMindoTheme;
  bool _showMyThemes = false, _loading = true;
  String? _error;
  bool _purchaseBusy = false;
  Map<String, dynamic> _prices = {'15': 0, '30': 0, '0': 0};
  List<Map<String,dynamic>> _mindoThemes = [], _myThemes = [];
  @override void initState() { super.initState(); _selectedMindoTheme=widget.selectedMindoTheme; _loadThemes(); }
  Future<void> _loadThemes() async {
    if(mounted) setState((){_loading=true;_error=null;});
    try {
      // Await differently typed API results separately; Future.wait infers
      // List<Object?> for this mixed collection and breaks typed assignments.
      final mindoThemes = await api.getRoomThemes(widget.token, mine: false);
      final myThemes = await api.getRoomThemes(widget.token, mine: true);
      final prices = await api.getRoomThemePricing(widget.token);
      if (!mounted) return;
      setState(() {
        _mindoThemes = mindoThemes;
        _myThemes = myThemes;
        _prices = Map<String, dynamic>.from(prices);
        _loading = false;
      });
    }
    catch(e){if(!mounted)return;setState((){_error=e.toString().replaceFirst('Exception: ','');_loading=false;});}
  }
  Future<void> _openCustomize() async {
    final result=await Navigator.of(context).push<Map<String,dynamic>>(MaterialPageRoute(builder:(_)=>MindoCustomizeThemeScreen(token:widget.token)));
    if(result==null||!mounted)return; await _loadThemes(); if(!mounted)return; setState(()=>_showMyThemes=true);
    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('Theme uploaded to Cloudflare R2 and submitted for review.')));
  }

  Future<void> _purchaseTheme(Map<String,dynamic> theme) async {
    if (_purchaseBusy) return;
    final id = theme['id']?.toString() ?? '';
    final days = (theme['validity_days'] as num?)?.toInt() ?? 15;
    if (id.isEmpty || ![0,15,30].contains(days)) return;
    final price = (_prices['$days'] as num?)?.toInt() ?? 0;
    final action = theme['status'] == 'expired' ? 'Renew' : 'Activate';
    final confirm = await showDialog<bool>(context: context, builder: (ctx) => AlertDialog(
      backgroundColor: const Color(0xFF21132B),
      title: Text('$action theme?', style: const TextStyle(color: Colors.white)),
      content: Text(price == 0 ? 'This theme is configured as free. Continue?' : 'This will deduct $price M Coins from your wallet. Continue?',
        style: const TextStyle(color: Colors.white70)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx,false), child: const Text('Cancel')),
        ElevatedButton(onPressed: () => Navigator.pop(ctx,true), child: Text(action)),
      ],
    ));
    if (confirm != true || !mounted) return;
    setState(() => _purchaseBusy = true);
    try {
      final result = await api.purchaseRoomTheme(widget.token,id,validityDays:days,
        idempotencyKey: '${DateTime.now().microsecondsSinceEpoch}-$id');
      final activated = result['theme'] is Map ? Map<String,dynamic>.from(result['theme']) : <String,dynamic>{};
      final url = activated['image_url']?.toString();
      if (url != null && url.isNotEmpty) widget.onApplyRemoteTheme(id,url);
      await _loadThemes();
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(result['message']?.toString() ?? 'Theme activated')));
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.toString().replaceFirst('Exception: ',''))));
    } finally {
      if (mounted) setState(() => _purchaseBusy = false);
    }
  }

  Widget _card({required Widget image,required String title,required String status,required VoidCallback? onTap,String? detail}) => InkWell(onTap:onTap,borderRadius:BorderRadius.circular(18),child:Container(decoration:BoxDecoration(borderRadius:BorderRadius.circular(18),border:Border.all(color:const Color(0xFFB64BEA),width:1.3)),child:ClipRRect(borderRadius:BorderRadius.circular(15),child:Stack(fit:StackFit.expand,children:[image,Align(alignment:Alignment.bottomLeft,child:Container(width:double.infinity,padding:const EdgeInsets.all(8),color:Colors.black.withOpacity(.7),child:Column(mainAxisSize:MainAxisSize.min,crossAxisAlignment:CrossAxisAlignment.start,children:[Text(title,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Color(0xFFFFD84D),fontWeight:FontWeight.bold,fontSize:12)),Text(detail==null?status:'$status • $detail',maxLines:2,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Colors.white,fontSize:10))])))]))));
  Widget _grid(List<Map<String,dynamic>> items,{required bool mine}) {
    if(items.isEmpty)return Center(child:Text(mine?'No personal themes yet. Tap + to upload.':'No MINDO themes available yet.',style:const TextStyle(color:Colors.white70)));
    return GridView.builder(padding:const EdgeInsets.all(15),itemCount:items.length,gridDelegate:const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount:2,crossAxisSpacing:12,mainAxisSpacing:14,childAspectRatio:.72),itemBuilder:(context,i){
      final t=items[i],url=t['image_url']?.toString()??'',title=t['title']?.toString()??(mine?'My Theme':'MINDO Theme'),status=t['status']?.toString()??'pending';
      final expiry=t['expires_at']?.toString(); final days=(t['validity_days'] as num?)?.toInt()??15;
      final price=(_prices['$days'] as num?)?.toInt()??0;
      final detail=mine?(status=='rejected'?(t['rejection_reason']?.toString()??'Rejected'):status=='active'?(expiry==null?'Forever / no expiry': 'Expires ${expiry.length>=10?expiry.substring(0,10):expiry}'):(status=='approved'?'Ready • ${price==0?'Free':'$price M Coins'}':status=='expired'?'Renew • ${price==0?'Free':'$price M Coins'}':'Moderation: ${t['moderation_status']??'pending'}')): 'Official MINDO Theme';
      final canApply = !mine || status=='active';
      final canBuy = mine && (status=='approved'||status=='expired');
      return _card(image:url.isEmpty?const ColoredBox(color:Color(0xFF28143A)):Image.network(url,fit:BoxFit.cover,errorBuilder:(_,__,___)=>const ColoredBox(color:Color(0xFF28143A))),title:title,status:canBuy?(status=='expired'?'RENEW':'ACTIVATE'):status.toUpperCase(),detail:detail,onTap:url.isEmpty?null:canBuy?()=>_purchaseTheme(t):canApply?(){widget.onApplyRemoteTheme(t['id'].toString(), url);ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text('$title applied to your room.')));}:null);
    });
  }
  Widget _tab(String label,bool active,VoidCallback tap)=>Expanded(child:InkWell(onTap:tap,borderRadius:BorderRadius.circular(24),child:Container(padding:const EdgeInsets.symmetric(vertical:12),decoration:BoxDecoration(color:active?const Color(0xFF641A87):Colors.transparent,borderRadius:BorderRadius.circular(24),border:active?Border.all(color:const Color(0xFFDF67FF),width:1.5):null),alignment:Alignment.center,child:Text(label,style:TextStyle(color:active?Colors.white:Colors.white70,fontWeight:FontWeight.bold,fontSize:13)))));
  @override Widget build(BuildContext context)=>Scaffold(backgroundColor:const Color(0xFF090410),appBar:AppBar(backgroundColor:const Color(0xFF100719),foregroundColor:Colors.white,title:const Text('Theme',style:TextStyle(fontWeight:FontWeight.bold)),centerTitle:true,actions:[IconButton(onPressed:_openCustomize,tooltip:'Upload theme',icon:const Icon(Icons.add_circle_outline,color:Color(0xFFFFD36A),size:30)),IconButton(onPressed:_loadThemes,tooltip:'Refresh',icon:const Icon(Icons.refresh)),const SizedBox(width:4)]),body:Column(children:[const SizedBox(height:14),Padding(padding:const EdgeInsets.symmetric(horizontal:16),child:Container(padding:const EdgeInsets.all(5),decoration:BoxDecoration(color:const Color(0xFF24132F),borderRadius:BorderRadius.circular(28),border:Border.all(color:const Color(0xFF75418C))),child:Row(children:[_tab('MINDO Theme',!_showMyThemes,()=>setState(()=>_showMyThemes=false)),_tab('My Theme',_showMyThemes,()=>setState(()=>_showMyThemes=true))]))),Expanded(child:_loading?const Center(child:CircularProgressIndicator(color:Color(0xFFD96AFF))):_error!=null?Center(child:Padding(padding:const EdgeInsets.all(22),child:Column(mainAxisSize:MainAxisSize.min,children:[Text(_error!,textAlign:TextAlign.center,style:const TextStyle(color:Colors.white70)),const SizedBox(height:12),OutlinedButton(onPressed:_loadThemes,child:const Text('Retry'))]))):RefreshIndicator(onRefresh:_loadThemes,child:_grid(_showMyThemes?_myThemes:_mindoThemes,mine:_showMyThemes))) ]));
}

class MindoCustomizeThemeScreen extends StatefulWidget {
  final String token;
  const MindoCustomizeThemeScreen({super.key,required this.token});
  @override State<MindoCustomizeThemeScreen> createState()=>_MindoCustomizeThemeScreenState();
}
class _MindoCustomizeThemeScreenState extends State<MindoCustomizeThemeScreen> {
  File? _image; int _validityDays=15; bool _uploading=false; String _title='My Theme';
  Map<String, dynamic> _prices = {'15': 0, '30': 0, '0': 0};
  @override void initState() { super.initState(); _loadPricing(); }
  Future<void> _loadPricing() async { try { final p=await api.getRoomThemePricing(widget.token); if(mounted)setState(()=>_prices=p); } catch (_) {} }
  int get _selectedPrice => (_prices['$_validityDays'] as num?)?.toInt() ?? 0;
  Future<void> _chooseImage() async {final p=await ImagePicker().pickImage(source:ImageSource.gallery,imageQuality:90);if(p!=null&&mounted)setState(()=>_image=File(p.path));}
  Future<void> _upload() async {if(_image==null||_uploading)return;setState(()=>_uploading=true);try{final r=await api.uploadRoomTheme(widget.token,_image!,validityDays:_validityDays,title:_title);if(!mounted)return;Navigator.of(context).pop(r['theme'] is Map?Map<String,dynamic>.from(r['theme']):<String,dynamic>{});}catch(e){if(mounted)ScaffoldMessenger.of(context).showSnackBar(SnackBar(content:Text(e.toString().replaceFirst('Exception: ',''))));}finally{if(mounted)setState(()=>_uploading=false);}}
  Widget _validity(int days,String label)=>RadioListTile<int>(value:days,groupValue:_validityDays,onChanged:_uploading?null:(v)=>setState(()=>_validityDays=v??15),activeColor:const Color(0xFFD96AFF),title:Text(label,style:const TextStyle(color:Colors.white)),contentPadding:EdgeInsets.zero);
  @override Widget build(BuildContext context)=>Scaffold(backgroundColor:const Color(0xFF0B0612),appBar:AppBar(backgroundColor:const Color(0xFF100719),foregroundColor:Colors.white,title:const Text('Customize theme'),centerTitle:true),body:ListView(padding:const EdgeInsets.fromLTRB(20,18,20,30),children:[InkWell(onTap:_uploading?null:_chooseImage,borderRadius:BorderRadius.circular(22),child:Container(height:270,decoration:BoxDecoration(color:const Color(0xFF1A1025),borderRadius:BorderRadius.circular(22),border:Border.all(color:const Color(0xFFB75CE8),width:1.5)),child:_image==null?const Column(mainAxisAlignment:MainAxisAlignment.center,children:[Icon(Icons.add_a_photo_outlined,color:Color(0xFFE5A4FF),size:54),SizedBox(height:12),Text('Choose your theme',style:TextStyle(color:Colors.white,fontSize:17,fontWeight:FontWeight.bold)),SizedBox(height:6),Text('PNG, JPG or WEBP • Maximum 12 MB',style:TextStyle(color:Colors.white60))]):ClipRRect(borderRadius:BorderRadius.circular(20),child:Image.file(_image!,fit:BoxFit.cover)))),const SizedBox(height:18),TextField(onChanged:(v)=>_title=v,maxLength:80,style:const TextStyle(color:Colors.white),decoration:const InputDecoration(labelText:'Theme name',labelStyle:TextStyle(color:Color(0xFFE5A4FF)))),const SizedBox(height:12),const Text('Validity period',style:TextStyle(color:Colors.white,fontWeight:FontWeight.bold,fontSize:16)),_validity(15,'15 days'),_validity(30,'30 days'),_validity(0,'Forever'),Padding(padding:const EdgeInsets.only(top:4,bottom:12),child:Text(_selectedPrice==0?'Price: Free (configured by MINDO Admin)':'Price: $_selectedPrice M Coins (configured by MINDO Admin)',style:const TextStyle(color:Color(0xFFFFD36A),fontWeight:FontWeight.bold))),const Text('Uploaded images are stored in private Cloudflare R2 and submitted for admin review. Your theme becomes usable after approval. The 24-hour path requires moderation clearance.',style:TextStyle(color:Color(0xFFFFC5D0),fontSize:12),textAlign:TextAlign.center),const SizedBox(height:18),SizedBox(height:52,child:ElevatedButton(onPressed:_image==null||_uploading?null:_upload,style:ElevatedButton.styleFrom(backgroundColor:const Color(0xFF7B20A7),foregroundColor:Colors.white),child:_uploading?const SizedBox(width:22,height:22,child:CircularProgressIndicator(strokeWidth:2,color:Colors.white)):const Text('Upload Theme',style:TextStyle(fontSize:16,fontWeight:FontWeight.bold))))]));
}

class RoomMembersScreen extends StatefulWidget {
  final String token;
  final String roomId;
  final String roomName;
  final ValueChanged<Map<String, dynamic>>? onOpenMiniProfile;

  const RoomMembersScreen({
    super.key,
    required this.token,
    required this.roomId,
    required this.roomName,
    this.onOpenMiniProfile,
  });

  @override
  State<RoomMembersScreen> createState() => _RoomMembersScreenState();
}

class _RoomMembersScreenState extends State<RoomMembersScreen> {
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _members = [];
  int _occupiedCount = 0;
  int _listenerCount = 0;

  @override
  void initState() {
    super.initState();
    _loadMembers();
  }

  Future<void> _loadMembers() async {
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    try {
      final result = await api.getRoomMembers(widget.token, widget.roomId);
      final rawMembers = result['members'];
      final rawSeats = result['seats'];
      final members = <Map<String, dynamic>>[];

      // The server's presence list includes seated users and listeners.
      if (rawMembers is List) {
        for (final rawMember in rawMembers) {
          if (rawMember is Map) {
            members.add(Map<String, dynamic>.from(rawMember));
          }
        }
      } else if (rawSeats is List) {
        // Backward-compatible fallback while an older server is deployed.
        for (final rawSeat in rawSeats) {
          if (rawSeat is! Map) continue;
          final user = rawSeat['user'];
          if (user is Map) {
            members.add({
              ...Map<String, dynamic>.from(user),
              'seat_number': rawSeat['seatNumber'],
            });
          }
        }
      }

      members.sort((a, b) {
        final aSeat = int.tryParse('${a['seat_number']}') ?? 0;
        final bSeat = int.tryParse('${b['seat_number']}') ?? 0;
        if (aSeat == 0 && bSeat != 0) return 1;
        if (bSeat == 0 && aSeat != 0) return -1;
        return aSeat.compareTo(bSeat);
      });
      final occupiedCount = int.tryParse(
            '${result['occupiedMemberCount'] ?? result['occupied_member_count'] ?? members.where((m) => m['seat_number'] != null).length}',
          ) ?? 0;
      final listenerCount = int.tryParse(
            '${result['listenerCount'] ?? result['listener_count'] ?? members.where((m) => m['seat_number'] == null).length}',
          ) ?? 0;

      if (!mounted) return;
      setState(() {
        _members = members;
        _occupiedCount = occupiedCount;
        _listenerCount = listenerCount;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  String _displayName(Map<String, dynamic> user) {
    final displayName = user['display_name']?.toString().trim() ?? '';
    if (displayName.isNotEmpty) return displayName;
    final username = user['username']?.toString().trim() ?? '';
    if (username.isNotEmpty) return username;
    return 'MINDO Member';
  }

  Widget _memberCountItem(String label, int count, IconData icon, Color color) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, color: color, size: 21),
        const SizedBox(height: 5),
        Text(
          '$count',
          style: TextStyle(color: color, fontSize: 20, fontWeight: FontWeight.w900),
        ),
        const SizedBox(height: 2),
        Text(
          label,
          textAlign: TextAlign.center,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white70, fontSize: 9, fontWeight: FontWeight.w700),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    const background = Color(0xFF211A35);
    const gold = Color(0xFFFFD36A);

    return Scaffold(
      backgroundColor: background,
      appBar: AppBar(
        backgroundColor: background,
        foregroundColor: Colors.white,
        title: Text(
          '${widget.roomName} Members',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
        ),
        actions: [
          IconButton(
            tooltip: 'Refresh members',
            onPressed: _loadMembers,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(16, 14, 16, 10),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 15),
            decoration: BoxDecoration(
              gradient: const LinearGradient(
                colors: [Color(0xFF4B286E), Color(0xFF291B43)],
              ),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: gold.withOpacity(.7)),
            ),
            child: Row(
              children: [
                Expanded(child: _memberCountItem('ROOM MEMBERS', _members.length, Icons.groups_rounded, gold)),
                Container(width: 1, height: 42, color: Colors.white24),
                Expanded(child: _memberCountItem('OCCUPIED', _occupiedCount, Icons.mic_rounded, gold)),
                Container(width: 1, height: 42, color: Colors.white24),
                Expanded(child: _memberCountItem('LISTENERS', _listenerCount, Icons.headphones_rounded, gold)),
              ],
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(
                    child: CircularProgressIndicator(color: gold),
                  )
                : _error != null
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(Icons.wifi_off_rounded, color: gold, size: 42),
                              const SizedBox(height: 12),
                              Text(
                                _error!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(color: Colors.white70),
                              ),
                              const SizedBox(height: 12),
                              OutlinedButton.icon(
                                onPressed: _loadMembers,
                                icon: const Icon(Icons.refresh_rounded),
                                label: const Text('Try Again'),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _members.isEmpty
                        ? const Center(
                            child: Text(
                              'No active members are in this room yet.',
                              style: TextStyle(color: Colors.white70),
                            ),
                          )
                        : RefreshIndicator(
                            onRefresh: _loadMembers,
                            child: ListView.separated(
                              physics: const AlwaysScrollableScrollPhysics(),
                              padding: const EdgeInsets.fromLTRB(14, 4, 14, 20),
                              itemCount: _members.length,
                              separatorBuilder: (_, __) => Divider(
                                color: Colors.white.withOpacity(.10),
                                height: 1,
                              ),
                              itemBuilder: (context, index) {
                                final member = _members[index];
                                final avatar = member['avatar_url']?.toString() ?? '';
                                final seatNumber = int.tryParse('${member['seat_number']}');
                                final seat = seatNumber?.toString();
                                final publicUid = member['public_uid']?.toString() ?? '';

                                return ListTile(
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                  leading: GestureDetector(
                                    onTap: widget.onOpenMiniProfile == null ? null : () => widget.onOpenMiniProfile!(member),
                                    child: CircleAvatar(
                                      radius: 25,
                                      backgroundColor: const Color(0xFF694A91),
                                      backgroundImage: avatar.isNotEmpty ? NetworkImage(avatar) : null,
                                      child: avatar.isEmpty ? const Icon(Icons.person, color: Colors.white) : null,
                                    ),
                                  ),
                                  title: Text(
                                    _displayName(member),
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  subtitle: Text(
                                    '${publicUid.isEmpty ? '' : 'ID: $publicUid  •  '}${seat == null ? 'Listener' : 'Seat $seat'}',
                                    style: const TextStyle(color: Colors.white60, fontSize: 12),
                                  ),
                                  trailing: Icon(seat == null ? Icons.headphones_rounded : Icons.mic_rounded, color: gold),
                                );
                              },
                            ),
                          ),
          ),
        ],
      ),
    );
  }
}


// ============================================================
// MINDO GLOBAL WEALTH RANKING
// Top 50 global gift senders; TOP 1-3 use supplied podium/frame assets.
// ============================================================
class GlobalWealthRankingScreen extends StatefulWidget {
  final String token;
  const GlobalWealthRankingScreen({super.key, required this.token});

  @override
  State<GlobalWealthRankingScreen> createState() => _GlobalWealthRankingScreenState();
}

class _GlobalWealthRankingScreenState extends State<GlobalWealthRankingScreen> {
  static const Color _gold = Color(0xFFFFD76A);
  String _period = 'daily';
  String _category = 'wealth';
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _ranking = [];
  Map<String, dynamic>? _myRank;
  DateTime? _periodEnd;
  final Map<String, List<Map<String, dynamic>>> _rankingCache = {};
  final Map<String, Map<String, dynamic>?> _myRankCache = {};
  final Map<String, DateTime?> _periodEndCache = {};
  int _loadRequestId = 0;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  // One shared Golden Royal visual theme for Daily, Weekly and Monthly.
  static const Color _royalDark = Color(0xFF1B0D08);
  static const Color _royalBrown = Color(0xFF3A1D0B);
  static const Color _royalGold = Color(0xFFFFC84A);
  static const Color _royalLight = Color(0xFFFFE7A0);

  @override
  void initState() {
    super.initState();
    _load();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (_) => _updateCountdown());
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final requestId = ++_loadRequestId;
    final requestCategory = _category;
    final requestPeriod = _period;
    final cacheKey = '$requestCategory|$requestPeriod';
    final cachedRanking = _rankingCache[cacheKey];
    final hasCachedData = cachedRanking != null;

    // Keep the current/previous ranking visible while a new tab refreshes.
    if (mounted) {
      setState(() {
        _error = null;
        if (hasCachedData) {
          _ranking = List<Map<String, dynamic>>.from(cachedRanking);
          _myRank = _myRankCache[cacheKey];
          _periodEnd = _periodEndCache[cacheKey];
          _loading = false;
        } else {
          // Keep the last visible ranking on screen while the newly selected
          // category/period is fetched. Only show the initial loader when there
          // is no content to display yet.
          _loading = _ranking.isEmpty;
        }
      });
    }

    try {
      final result = requestCategory == 'agency'
          ? await api.getGlobalAgencyRanking(widget.token, requestPeriod)
          : await api.getGlobalUserRanking(widget.token, requestCategory, requestPeriod);
      final raw = result['ranking'];
      final list = raw is List
          ? raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
          : <Map<String, dynamic>>[];
      final me = result['my_rank'];
      final endRaw = result['period_end']?.toString();
      final end = endRaw == null ? null : DateTime.tryParse(endRaw)?.toLocal();
      final limited = list.take(
        (requestCategory == 'wealth' || requestCategory == 'charm' || requestCategory == 'agency') ? 30 : 50,
      ).toList();

      // Cache the result for instant return when the user revisits this tab.
      _rankingCache[cacheKey] = limited;
      _myRankCache[cacheKey] =
          me is Map ? Map<String, dynamic>.from(me) : null;
      _periodEndCache[cacheKey] = end;

      if (!mounted || requestId != _loadRequestId) return;
      setState(() {
        _ranking = limited;
        _myRank = _myRankCache[cacheKey];
        _periodEnd = end;
        _loading = false;
        _error = null;
      });
      _updateCountdown();
    } catch (e) {
      if (!mounted || requestId != _loadRequestId) return;
      setState(() {
        _error = hasCachedData
            ? null
            : e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  void _updateCountdown() {
    final end = _periodEnd;
    if (end == null || !mounted) return;
    final next = end.difference(DateTime.now());
    setState(() => _remaining = next.isNegative ? Duration.zero : next);
  }

  int _coins(Map<String, dynamic> user) {
    final value = user['total_coins'] ?? user['coins_sent'] ?? 0;
    return value is num ? value.toInt() : int.tryParse(value.toString()) ?? 0;
  }

  String _compact(int value) {
    if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(value % 1000000 == 0 ? 0 : 1)}M';
    if (value >= 1000) return '${(value / 1000).toStringAsFixed(value % 1000 == 0 ? 0 : 1)}K';
    return value.toString();
  }

  String _countdownText() {
    final d = _remaining.inDays;
    final h = _remaining.inHours.remainder(24).toString().padLeft(2, '0');
    final m = _remaining.inMinutes.remainder(60).toString().padLeft(2, '0');
    final s = _remaining.inSeconds.remainder(60).toString().padLeft(2, '0');
    return d > 0 ? '${d}d  $h:$m:$s' : '$h:$m:$s';
  }

  String _displayName(Map<String, dynamic> user) =>
      (user['display_name'] ?? user['username'] ?? user['name'] ?? 'MINDO User').toString();

  String _avatar(Map<String, dynamic> user) => (user['avatar_url'] ?? '').toString();

  Future<void> _openRankingProfile(Map<String, dynamic> user) async {
    final publicId = (user['id'] ?? '').toString();
    if (publicId.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('User profile is unavailable.')),
        );
      }
      return;
    }
    try {
      final result = await api.getPublicProfile(publicId);
      final profile = Map<String, dynamic>.from(result['user'] ?? result);
      if (!mounted) return;
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => PublicProfileScreen(user: profile, token: widget.token),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.toString().replaceFirst('Exception: ', ''))),
      );
    }
  }

  Widget _charmPodium(
    List<Map<String, dynamic>> top,
  ) {
    const asset = 'assets/ranking/charm/charm_ranking_frames.png';
    const imageAspect = 1671 / 941;
    final users = <int, Map<String, dynamic>>{
      1: top.isNotEmpty ? top[0] : <String, dynamic>{},
      2: top.length > 1 ? top[1] : <String, dynamic>{},
      3: top.length > 2 ? top[2] : <String, dynamic>{},
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = width / imageAspect;
        Widget avatarFor(int rank, double centerX, double centerY, double diameter) {
          final user = users[rank]!;
          final avatar = _avatar(user);
          return Positioned(
            left: width * centerX - diameter / 2,
            top: height * centerY - diameter / 2,
            width: diameter,
            height: diameter,
            child: GestureDetector(
              onTap: user.isEmpty ? null : () => _openRankingProfile(user),
              child: ClipOval(
                child: avatar.isNotEmpty
                    ? Image.network(
                        avatar,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Image.asset(
                          'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                          fit: BoxFit.cover,
                        ),
                      )
                    : Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                        fit: BoxFit.cover,
                      ),
              ),
            ),
          );
        }

        Widget nameFor(int rank, double left, double top, double boxWidth, double boxHeight) {
          final user = users[rank]!;
          return Positioned(
            left: width * left,
            top: height * top,
            width: width * boxWidth,
            height: height * boxHeight,
            child: Center(
              child: RoomCoverMarqueeRainbowText(
                text: user.isEmpty ? '*******' : _displayName(user),
                fontSize: 13,
                fontWeight: FontWeight.w900,
                scrollPixelsPerSecond: 27,
                startPause: const Duration(seconds: 2),
              ),
            ),
          );
        }

        Widget coinsFor(int rank, double left, double top, double boxWidth, double boxHeight) {
          final user = users[rank]!;
          return Positioned(
            left: width * left,
            top: height * top,
            width: width * boxWidth,
            height: height * boxHeight,
            child: Center(
              child: Text(
                user.isEmpty ? '' : _compact(_coins(user)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: const Color(0xFFFFE08A),
                  fontWeight: FontWeight.w900,
                  fontSize: 11.5,
                ),
              ),
            ),
          );
        }

        return SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // 1) Render avatars first, at their already-approved positions and sizes.
              // The circular DP clipping remains unchanged.
              // Frame 2 DP: position unchanged; all DPs enlarged by an additional 0.70%.
              avatarFor(2, (280 / 1671) - .017, (473 / 941) + .005, width * .145 * 1.03 * 1.03 * 1.02 * 1.015 * 1.007 * 1.005),
              // Frame 1 DP: position unchanged; all DPs enlarged by an additional 0.70%.
              avatarFor(1, (831 / 1671), (382 / 941) - .015, width * .185 * 1.02 * 1.03 * 1.02 * 1.01 * 1.007 * 1.005),
              // Frame 3 DP: 0.20% left from current position; all DPs enlarged by 0.70%.
              avatarFor(3, (1376 / 1671) + .025, (473 / 941) + .005, width * .145 * 1.03 * 1.03 * 1.015 * 1.007 * 1.005),
              // 2) Render the complete combined frame AFTER the DPs.
              // This keeps the 1/2/3 number badges and metallic rims in the foreground.
              Positioned.fill(
                child: IgnorePointer(
                  child: Image.asset(
                    asset,
                    fit: BoxFit.fill,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),
              // Name positions follow their corresponding DP adjustments.
              nameFor(2, .065, .685, .19, .075),
              nameFor(1, .375, .620, .255, .075),
              nameFor(3, .765, .685, .19, .075),
              coinsFor(2, .075, .7935, .19, .070),
              coinsFor(1, .375, .765, .255, .070),
              coinsFor(3, .775, .7935, .19, .070),
            ],
          ),
        );
      },
    );
  }


  Widget _wealthPodium(List<Map<String, dynamic>> top) {
    const asset = 'assets/ranking/wealth/frames/wealth_ranking_frames.png';
    const imageWidth = 1671.0;
    const imageHeight = 941.0;
    final users = <int, Map<String, dynamic>>{
      1: top.isNotEmpty ? top[0] : <String, dynamic>{},
      2: top.length > 1 ? top[1] : <String, dynamic>{},
      3: top.length > 2 ? top[2] : <String, dynamic>{},
    };

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = width * imageHeight / imageWidth;

        Widget avatarFor(int rank, double centerX, double centerY, double diameter) {
          final user = users[rank]!;
          final avatar = _avatar(user);
          return Positioned(
            left: width * centerX - diameter / 2,
            top: height * centerY - diameter / 2,
            width: diameter,
            height: diameter,
            child: GestureDetector(
              onTap: user.isEmpty ? null : () => _openRankingProfile(user),
              child: ClipOval(
                child: avatar.isNotEmpty
                    ? Image.network(
                        avatar,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Image.asset(
                          'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                          fit: BoxFit.cover,
                        ),
                      )
                    : Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                        fit: BoxFit.cover,
                      ),
              ),
            ),
          );
        }

        Widget nameFor(int rank, double left, double topY, double boxWidth, double boxHeight) {
          final user = users[rank]!;
          return Positioned(
            left: width * left,
            top: height * topY,
            width: width * boxWidth,
            height: height * boxHeight,
            child: Center(
              child: RoomCoverMarqueeRainbowText(
                text: user.isEmpty ? '*******' : _displayName(user),
                fontSize: rank == 1 ? 13 : 11,
                fontWeight: FontWeight.w900,
                scrollPixelsPerSecond: 27,
                startPause: const Duration(seconds: 2),
              ),
            ),
          );
        }

        Widget coinsFor(int rank, double left, double topY, double boxWidth, double boxHeight) {
          final user = users[rank]!;
          return Positioned(
            left: width * left,
            top: height * topY,
            width: width * boxWidth,
            height: height * boxHeight,
            child: Center(
              child: Text(
                user.isEmpty ? '' : _compact(_coins(user)),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Color(0xFFFFE08A),
                  fontWeight: FontWeight.w900,
                  fontSize: 11.5,
                ),
              ),
            ),
          );
        }

        return SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Circular avatars are clipped and placed behind the transparent
              // openings in the single combined Wealth frame image.
              // Enlarge all three podium avatars by a further 1.5% and position them 0.25% lower.
              avatarFor(2, 273.8 / imageWidth, (496.5 / imageHeight) - .0075, width * .165 * 1.02 * 1.015 * .98 * 1.02 * 1.02 * 1.015),
              avatarFor(1, 834.5 / imageWidth, (404.2 / imageHeight) - .0075, width * .205 * 1.02 * 1.015 * 1.02 * 1.02 * 1.015),
              avatarFor(3, 1394.9 / imageWidth, (495.8 / imageHeight) - .0075, width * .165 * 1.02 * 1.015 * .98 * 1.02 * 1.02 * 1.015),

              // Keep the complete combined frame artwork in front of the DPs.
              Positioned.fill(
                child: IgnorePointer(
                  child: Image.asset(
                    asset,
                    fit: BoxFit.fill,
                    errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                  ),
                ),
              ),

              // User names inside the three name plates.
              nameFor(2, .045, .740, .245, .065),
              // Move Frame 1 name a further 1% downward.
              nameFor(1, .355, .685, .290, .075),
              nameFor(3, .710, .740, .245, .065),

              // Move Frame 1 coin total a further 1% downward.
              coinsFor(2, .055, .800, .230, .060),
              coinsFor(1, .370, .805, .260, .065),
              coinsFor(3, .720, .800, .230, .060),
            ],
          ),
        );
      },
    );
  }

  Widget _wealthUserRow(int index, Map<String, dynamic> user) {
    final rank = index + 4;
    final avatar = _avatar(user);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
      decoration: BoxDecoration(
        // Semi-transparent Wealth rank row so the screen artwork remains visible.
        gradient: const LinearGradient(
          colors: [Color(0x66794B20), Color(0x804A2A12), Color(0x66794B20)],
        ),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0x99F5C66A), width: 1),
      ),
      child: Row(children: [
        SizedBox(width: 27,
          child: Text('$rank', textAlign: TextAlign.center,
            style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w900))),
        const SizedBox(width: 7),
        GestureDetector(
          onTap: () => _openRankingProfile(user),
          child: Container(
            width: 49, height: 49,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFFFFD36B), width: 1.5)),
            child: ClipOval(
              child: avatar.isNotEmpty
                  ? Image.network(avatar, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png', fit: BoxFit.cover))
                  : Image.asset('assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png', fit: BoxFit.cover),
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Center(
            child: RoomCoverMarqueeRainbowText(
              text: _displayName(user),
              fontSize: 13,
              fontWeight: FontWeight.w900,
              scrollPixelsPerSecond: 27,
              startPause: const Duration(seconds: 2),
              alignStart: true,
            ),
          ),
        ),
        Image.asset('assets/mindo_coin.png', width: 16, height: 16, fit: BoxFit.contain),
        const SizedBox(width: 4),
        Text(_compact(_coins(user)), style: const TextStyle(
          color: Color(0xFFFFE08A), fontWeight: FontWeight.w900, fontSize: 13)),
      ]),
    );
  }

  Widget _avatarImage(Map<String, dynamic> user, double size, {String? frameAsset, int rank = 1}) {
    final url = _avatar(user);
    final frameColors = rank == 1
        ? const [Color(0xFFFFF0A6), Color(0xFFFFB51E), Color(0xFF9B4D08)]
        : rank == 2
            ? const [Color(0xFFEAF5FF), Color(0xFF79BFFF), Color(0xFF315A9B)]
            : const [Color(0xFFFFD7E8), Color(0xFFFF82B6), Color(0xFF9B315F)];
    return Container(
      width: size + 22,
      height: size + 22,
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(colors: frameColors),
        boxShadow: [BoxShadow(color: frameColors[1].withOpacity(.65), blurRadius: rank == 1 ? 18 : 11)],
        border: Border.all(color: const Color(0xFFFFF0B5), width: 1.5),
      ),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFF4A250D)),
        child: ClipOval(
          child: url.isNotEmpty
              ? Image.network(url, fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Image.asset('assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png', fit: BoxFit.cover))
              : Image.asset('assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png', fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => Container(color: const Color(0xFF321807),
                    alignment: Alignment.center, child: const Text('M', style: TextStyle(
                      color: Color(0xFFFFD15B), fontSize: 28, fontWeight: FontWeight.w900)))),
        ),
      ),
    );
  }

  // Shared capsule-style segmented control for the four ranking categories.
  Widget _categoryButton(String label, String value) {
    final selected = _category == value;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (_category == value) return;
          setState(() => _category = value);
          if (value != 'room' && value != 'reward') _load();
        },
        child: Container(
          margin: const EdgeInsets.all(2),
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFFFFF0A8), Color(0xFFFFC12F), Color(0xFFE98716)],
                  )
                : null,
            color: selected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(40),
            border: selected
                ? Border.all(color: const Color(0xFFFFF4C9), width: 1)
                : null,
            boxShadow: selected
                ? const [BoxShadow(color: Color(0x99FFB52E), blurRadius: 12, spreadRadius: 1)]
                : const [],
          ),
          alignment: Alignment.center,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: selected ? const Color(0xFF48200A) : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 12,
                letterSpacing: .3,
              ),
            ),
          ),
        ),
      ),
    );
  }

  // Same capsule style is reused for Daily / Weekly / Monthly.
  Widget _periodButton(String label, String value) {
    final selected = _period == value;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (_period == value) return;
          setState(() => _period = value);
          _load();
        },
        child: Container(
          margin: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
          padding: const EdgeInsets.symmetric(vertical: 6.5, horizontal: 3),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFFFFF0A8), Color(0xFFFFC12F), Color(0xFFE98716)],
                  )
                : null,
            color: selected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(40),
            border: selected
                ? Border.all(color: const Color(0xFFFFF4C9), width: 1)
                : null,
            boxShadow: selected
                ? const [BoxShadow(color: Color(0x99FFB52E), blurRadius: 12, spreadRadius: 1)]
                : const [],
          ),
          alignment: Alignment.center,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: selected ? const Color(0xFF48200A) : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 12,
                letterSpacing: .3,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _rankingSegmentShell({required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: const Color(0x5525132E),
        borderRadius: BorderRadius.circular(50),
        border: Border.all(color: const Color(0xFFFFC84A), width: 1.2),
        boxShadow: const [
          BoxShadow(color: Color(0x665E19A8), blurRadius: 13, spreadRadius: 1),
          BoxShadow(color: Color(0x44FFB52E), blurRadius: 7),
        ],
      ),
      child: child,
    );
  }

  Widget _podiumUser(int rank, Map<String, dynamic> user) {
    final hasUser = user.isNotEmpty;
    final first = rank == 1;
    final accent = rank == 1 ? const Color(0xFFFFC52E)
        : rank == 2 ? const Color(0xFFB9D8F4) : const Color(0xFFCD8B58);
    final panelColors = rank == 1
        ? const [Color(0xFF75400D), Color(0xFF2B1307)]
        : rank == 2 ? const [Color(0xFF40536A), Color(0xFF171323)]
        : const [Color(0xFF70452D), Color(0xFF24101C)];
    final avatarSize = first ? 68.0 : 55.0;
    return Expanded(
      child: Padding(
        padding: EdgeInsets.only(top: first ? 0 : 25),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          // The rank number sits above the crown, as in the Golden Royal reference.
          Text('$rank', style: TextStyle(color: _royalLight,
            fontWeight: FontWeight.w900, fontSize: first ? 22 : 19,
            shadows: const [Shadow(color: Colors.black, blurRadius: 7)])),
          SizedBox(height: first ? 1 : 3),
          SizedBox(height: first ? 112 : 96, child: Stack(alignment: Alignment.center, clipBehavior: Clip.none, children: [
            Positioned(left: 0, child: Transform.rotate(angle: -0.42,
              child: Icon(Icons.air, size: first ? 48 : 40, color: accent.withOpacity(.95)))),
            Positioned(right: 0, child: Transform.rotate(angle: 0.42,
              child: Icon(Icons.air, size: first ? 48 : 40, color: accent.withOpacity(.95)))),
            Positioned(top: 0, child: Icon(Icons.workspace_premium_rounded,
              size: first ? 35 : 29, color: accent,
              shadows: [Shadow(color: accent.withOpacity(.8), blurRadius: 10)])),
            Positioned(bottom: 0, child: _avatarImage(user, avatarSize, rank: rank)),
          ])),
          const SizedBox(height: 5),
          Container(width: double.infinity, padding: const EdgeInsets.fromLTRB(5, 8, 5, 9),
            decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: panelColors),
              borderRadius: const BorderRadius.vertical(top: Radius.circular(15), bottom: Radius.circular(7)),
              border: Border.all(color: accent, width: first ? 2 : 1.2),
              boxShadow: [BoxShadow(color: accent.withOpacity(.25), blurRadius: 12)]),
            child: Column(children: [
              Text('TOP $rank', style: TextStyle(color: accent, fontWeight: FontWeight.w900, fontSize: first ? 13 : 11)),
              const SizedBox(height: 3),
              Text(hasUser ? _displayName(user) : '*******', maxLines: 1, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: first ? 13 : 11)),
              if (hasUser)
                Text('Lv.${user['level'] ?? 1}  •  ${user['country'] ?? ''}', maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: Colors.white70, fontSize: 9)),
              const SizedBox(height: 3),
              if (hasUser)
                Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Image.asset('assets/mindo_coin.png', width: 15, height: 15, fit: BoxFit.contain),
                  const SizedBox(width: 3),
                  Flexible(child: Text(_compact(_coins(user)), maxLines: 1, style: TextStyle(color: _royalLight,
                    fontWeight: FontWeight.w900, fontSize: first ? 14 : 12))),
                ]),
            ])),
          Container(height: first ? 15 : 9, width: double.infinity,
            decoration: BoxDecoration(gradient: LinearGradient(colors: [accent, const Color(0xFF6B3108), accent]),
              borderRadius: const BorderRadius.vertical(bottom: Radius.circular(7)),
              boxShadow: [BoxShadow(color: accent.withOpacity(.35), blurRadius: 9)])),
        ]),
      ),
    );
  }

  // Agency Top 3 podium uses the dedicated transparent three-frame sprite sheet.
  // Daily, Weekly and Monthly share this renderer.
  Widget _agencyTopThree(List<Map<String, dynamic>> top) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = width * 941 / 1670 * 1.03;

        Widget avatar(int rank, Map<String, dynamic> user) {
          final baseCenterX = width * (rank == 1 ? 821 / 1670 : rank == 2 ? 275 / 1670 : 1372 / 1670);
          final baseCenterY = height * (rank == 1 ? 383 / 941 : 431 / 941);
          // Daily, Weekly and Monthly Agency DP adjustments:
          // Preserve prior positioning; latest request adds 0.20% right to Frame 3.
          // Frame 1 and Frame 2 horizontal positions remain unchanged.
          final centerX = baseCenterX +
              (rank == 1 ? width * (.015 - .01 + .003 - .002) :
               rank == 3 ? width * (.015 - .01 + .007 - .005 + .002) : 0);
          final centerY = baseCenterY +
              (rank == 2 || rank == 3 ? height * (.015 - (rank == 2 ? .005 : 0)) : 0);
          final baseDiameter = width * (rank == 1 ? 302 / 1670 : 224 / 1670);
          final previousSizeFactor = rank == 1 ? 1.015 : 1.02;
          final latestSizeFactor = rank == 1 ? 1.01 : 1.02;
          // Latest request: Frame 1 +1%, Frame 2 +2%, Frame 3 +2%.
          final requestedSizeFactor = rank == 1 ? 1.01 : 1.02;
          final diameter = baseDiameter * previousSizeFactor * 1.02 * 1.02 * latestSizeFactor * 1.02 * requestedSizeFactor * (rank == 1 ? 1.0 : 1.01);
          final url = _avatar(user);
          return Positioned(
            left: centerX - diameter / 2,
            top: centerY - diameter / 2,
            width: diameter,
            height: diameter,
            child: ClipOval(
              child: url.isNotEmpty
                  ? Image.network(
                      url,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                        fit: BoxFit.cover,
                      ),
                    )
                  : Image.asset(
                      'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                      fit: BoxFit.cover,
                    ),
            ),
          );
        }

        Widget nameBar(int rank, Map<String, dynamic> user) {
          final left = width * (rank == 1 ? 594 / 1670 : rank == 2 ? 96 / 1670 : 1200 / 1670);
          final barWidth = width * (rank == 1 ? 456 / 1670 : 360 / 1670);
          // Move each Agency name label 3% lower while keeping it centered in its bar.
          // Preserve the previous 3% downward name shift and add 0.30%.
          final top = height * ((rank == 1 ? 594 / 941 : 596 / 941) + .038);
          final barHeight = height * (rank == 1 ? 110 / 941 : 104 / 941);
          return Positioned(
            left: left,
            top: top,
            width: barWidth,
            height: barHeight,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 5),
                child: RoomCoverMarqueeRainbowText(
                  text: user.isEmpty ? '*******' : _displayName(user),
                  fontSize: 12,
                  fontWeight: FontWeight.w900,
                  scrollPixelsPerSecond: 25,
                  startPause: const Duration(seconds: 2),
                  alignStart: false,
                ),
              ),
            ),
          );
        }

        Widget coinValue(int rank, Map<String, dynamic> user) {
          // The two-coin stack is part of the artwork; place the value in the free right-hand area.
          // Move coin values 2% upward and 2% left; Center keeps them centered in the bar.
          final left = width * ((rank == 1 ? 760 / 1670 : rank == 2 ? 250 / 1670 : 1350 / 1670) - .02);
          final valueWidth = width * (rank == 1 ? 245 / 1670 : 190 / 1670);
          return Positioned(
            left: left,
            top: height * (735 / 941 - .02),
            width: valueWidth,
            height: height * 72 / 941,
            child: Center(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  _compact(_coins(user)),
                  maxLines: 1,
                  style: const TextStyle(
                    color: Color(0xFFFFE7A0),
                    fontSize: 11.5,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
            ),
          );
        }

        return Transform.translate(
          // Increase the frame sheet upward by 2%, keeping its lower edge anchored.
          offset: Offset(0, -(width * 941 / 1670) * .02),
          child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              for (var rank = 1; rank <= 3; rank++)
                avatar(
                  rank,
                  rank <= top.length ? top[rank - 1] : <String, dynamic>{},
                ),
              Positioned.fill(
                child: Image.asset(
                  'assets/ranking/agency/agency_ranking_frames.png',
                  fit: BoxFit.fill,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
              for (var rank = 1; rank <= 3; rank++) ...[
                nameBar(
                  rank,
                  rank <= top.length ? top[rank - 1] : <String, dynamic>{},
                ),
                coinValue(
                  rank,
                  rank <= top.length ? top[rank - 1] : <String, dynamic>{},
                ),
              ],
            ],
          ),
          ),
        );
      },
    );
  }

  Widget _userRow(int index, Map<String, dynamic> user) {
    if (_category == 'wealth') return _wealthUserRow(index, user);
    final rank = index + 4;
    final avatar = _avatar(user);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        // Semi-transparent Rank 4+ row lets the ranking background show through.
        gradient: LinearGradient(colors: _category == 'charm'
            ? [
                const Color(0xFF4A280F).withOpacity(.14),
                const Color(0xFF241208).withOpacity(.10),
              ]
            : [
                const Color(0xFF4A280F).withOpacity(.58),
                const Color(0xFF241208).withOpacity(.48),
              ]),
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: const Color(0xFFFFD15B), width: 1.5),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(.25), blurRadius: 7, offset: const Offset(0, 3))],
      ),
      child: Row(children: [
        SizedBox(width: 28, child: Text('$rank', textAlign: TextAlign.center,
          style: TextStyle(
            color: (_category == 'charm' || _category == 'agency') ? Colors.white : const Color(0xFFFFD46A),
            fontSize: 17,
            fontWeight: FontWeight.w900,
          ))),
        const SizedBox(width: 8),
        Container(padding: const EdgeInsets.all(2), decoration: BoxDecoration(shape: BoxShape.circle,
          border: Border.all(color: const Color(0xFFFFD46A), width: 1.5)),
          child: CircleAvatar(radius: 20, backgroundColor: Colors.brown.shade700,
            backgroundImage: avatar.isNotEmpty ? NetworkImage(avatar) : null,
            child: avatar.isEmpty ? const Icon(Icons.person, color: Colors.white70) : null)),
        const SizedBox(width: 4),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          RoomCoverMarqueeRainbowText(
            text: _displayName(user),
            fontSize: 13,
            fontWeight: FontWeight.w900,
            scrollPixelsPerSecond: 27,
            startPause: const Duration(seconds: 2),
            alignStart: true,
          ),
        ])),
        Image.asset('assets/mindo_coin.png', width: 16, height: 16, fit: BoxFit.contain),
        const SizedBox(width: 4),
        Text(_compact(_coins(user)), style: const TextStyle(color: Color(0xFFFFE08A), fontWeight: FontWeight.w900, fontSize: 13)),
      ]),
    );
  }

  Widget _myRankPanel() {
    final mine = _myRank;
    final rank = mine?['rank']?.toString() ?? '—';
    final coins = mine == null ? 0 : _coins(mine);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 7, 12, 12),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 13),
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [Color(0xFF63350D), Color(0xFF211006)]),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFFFD15B), width: 1.8),
        boxShadow: const [BoxShadow(color: Color(0x99FFB52E), blurRadius: 13)],
      ),
      child: Row(children: [
        // Show the actual rank number instead of the medal.
        SizedBox(
          width: 30,
          child: Text(rank, textAlign: TextAlign.center,
            style: const TextStyle(color: Color(0xFFFFD45E), fontWeight: FontWeight.w900, fontSize: 20)),
        ),
        const SizedBox(width: 9),
        const Expanded(child: Text('MY RANK', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 13, letterSpacing: .6))),
        Image.asset('assets/mindo_coin.png', width: 16, height: 16, fit: BoxFit.contain),
        const SizedBox(width: 5),
        Text(_compact(coins), style: const TextStyle(color: Color(0xFFFFE08A), fontWeight: FontWeight.w900, fontSize: 12)),
      ]),
    );
  }


  @override
  Widget build(BuildContext context) {
    final top = _ranking.take(3).toList();
    final rest = _ranking.length > 3 ? _ranking.skip(3).toList() : <Map<String, dynamic>>[];
    return Scaffold(
      backgroundColor: _royalDark,
      appBar: AppBar(
        backgroundColor: const Color(0xFF321807), foregroundColor: _royalLight, elevation: 0,
        title: const Column(mainAxisSize: MainAxisSize.min, children: [
          Text('MINDO VOICE CHAT', style: TextStyle(color: Color(0xFFFFD15B), fontWeight: FontWeight.w900, fontSize: 11, letterSpacing: 1.4)),
          Text('GLOBAL RANKING', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 15, letterSpacing: .8)),
        ]),
        centerTitle: true,
      ),
      body: Container(
        decoration: BoxDecoration(
          image: _category == 'wealth'
              ? const DecorationImage(
                  image: AssetImage('assets/ranking/wealth/backgrounds/wealth_gold_background.png'),
                  fit: BoxFit.cover,
                  opacity: .72,
                )
              : _category == 'charm'
                  ? const DecorationImage(
                      image: AssetImage('assets/ranking/charm/charm_rankings_daily_weekly_monthly.png'),
                      fit: BoxFit.cover,
                    )
                  : _category == 'room'
                      ? const DecorationImage(
                          image: AssetImage('assets/ranking/room/room_ranking_background.png'),
                          fit: BoxFit.cover,
                        )
                      : _category == 'agency'
                          ? const DecorationImage(
                              image: AssetImage('assets/ranking/agency/Agency_ranking_background.png'),
                              fit: BoxFit.cover,
                            )
                          : null,
          color: _category == 'reward' ? Colors.black : null,
          gradient: (_category == 'wealth' || _category == 'charm' || _category == 'room' || _category == 'agency' || _category == 'reward') ? null : const LinearGradient(
            begin: Alignment.topCenter, end: Alignment.bottomCenter,
            colors: [Color(0xFF6A370C), Color(0xFF321807), Color(0xFF160B06)]),
        ),
        child: Stack(children: [
          // Subtle palace columns and warm royal lighting, kept behind live ranking data.
          if (_category != 'charm' && _category != 'room' && _category != 'agency' && _category != 'reward') ...[
            Positioned(left: 0, top: 0, bottom: 0, child: Container(width: 9,
              decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFFFFE9A0), Color(0xFF8C4B12), Color(0xFFFFD15B)])))),
            Positioned(right: 0, top: 0, bottom: 0, child: Container(width: 9,
              decoration: const BoxDecoration(gradient: LinearGradient(colors: [Color(0xFFFFE9A0), Color(0xFF8C4B12), Color(0xFFFFD15B)])))),
          ],
          SafeArea(child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 9, 14, 7),
              child: _rankingSegmentShell(
                child: Row(children: [
                  _categoryButton('WEALTH', 'wealth'),
                  _categoryButton('CHARM', 'charm'),
                  _categoryButton('ROOM', 'room'),
                  _categoryButton('AGENCY', 'agency'),
                ]),
              ),
            ),
            if (_category != 'room' && _category != 'reward') ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(14, 2, 14, 7),
                child: _rankingSegmentShell(
                  child: Row(children: [
                    _periodButton('DAILY', 'daily'),
                    _periodButton('WEEKLY', 'weekly'),
                    _periodButton('MONTHLY', 'monthly'),
                  ]),
                ),
              ),
              Padding(padding: const EdgeInsets.only(bottom: 8), child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                Container(padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                  decoration: BoxDecoration(color: const Color(0xFF210F06), borderRadius: BorderRadius.circular(22),
                    border: Border.all(color: _royalGold, width: 1.2)),
                  child: Text('◷  ENDS IN  ${_countdownText()}', style: const TextStyle(color: _royalLight, fontWeight: FontWeight.w900, fontSize: 11))),
              ])),
            ],
            Expanded(child: _category == 'room'
                ? GlobalRoomRankingScreen(token: widget.token, embedded: true)
                : _loading
              ? const Center(child: CircularProgressIndicator(color: _royalGold))
              : _error != null
                ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.emoji_events_rounded, color: _royalGold, size: 48), const SizedBox(height: 10),
                    Text('${_category.toUpperCase()} ranking could not be loaded.', textAlign: TextAlign.center, style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 7), Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 11)),
                    const SizedBox(height: 12), OutlinedButton.icon(onPressed: _load, icon: const Icon(Icons.refresh), label: const Text('Retry')),
                  ])))
                : _category == 'wealth'
                    ? LayoutBuilder(builder: (context, constraints) {
                        // Keep Rank 4+ below the full combined podium image.
                        // The podium height follows its original 1671:941 aspect ratio.
                        final podiumHeight = (constraints.maxWidth - 26) * 941 / 1671;
                        return Stack(children: [
                          Positioned(
                            top: podiumHeight + 8,
                            left: 0,
                            right: 0,
                            bottom: 0,
                            child: ClipRect(
                              child: RefreshIndicator(
                                color: _royalGold,
                                onRefresh: _load,
                                child: ListView(
                                  padding: const EdgeInsets.fromLTRB(13, 0, 13, 10),
                                  children: [
                                    if (rest.isNotEmpty)
                                      ...rest.asMap().entries.map((e) => _wealthUserRow(e.key, e.value)),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          Positioned(
                            top: 0,
                            left: 13,
                            right: 13,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 5),
                              child: _wealthPodium(top),
                            ),
                          ),
                        ]);
                      })
                    : _category == 'agency'
                        ? LayoutBuilder(builder: (context, constraints) {
                            return Stack(children: [
                              Positioned(
                                top: 205,
                                left: 0,
                                right: 0,
                                bottom: 0,
                                child: ClipRect(
                                  child: RefreshIndicator(
                                    color: _royalGold,
                                    onRefresh: _load,
                                    child: ListView(
                                      padding: const EdgeInsets.fromLTRB(13, 0, 13, 10),
                                      children: [
                                        if (rest.isNotEmpty)
                                          ...rest.asMap().entries.map((e) => _userRow(e.key, e.value)),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                child: _agencyTopThree(top),
                              ),
                            ]);
                          })
                        : _category == 'charm'
                            ? Stack(children: [
                            // Rank 4+ scrolls underneath the fixed top-three podium.
                            Positioned(
                              top: 205,
                              left: 0,
                              right: 0,
                              bottom: 0,
                              child: ClipRect(
                                child: RefreshIndicator(
                                  color: _royalGold,
                                  onRefresh: _load,
                                  child: ListView(
                                    padding: const EdgeInsets.fromLTRB(13, 0, 13, 10),
                                    children: [
                                      if (rest.isNotEmpty)
                                        ...rest.asMap().entries.map((e) => _userRow(e.key, e.value)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            Positioned(top: 0, left: 13, right: 13, child: Container(
                              padding: const EdgeInsets.only(bottom: 5),
                              color: Colors.transparent,
                              child: _charmPodium(top),
                            )),
                          ])
                        : RefreshIndicator(color: _royalGold, onRefresh: _load, child: ListView(padding: const EdgeInsets.fromLTRB(13, 8, 13, 10), children: [
                            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              _podiumUser(2, top.length > 1 ? top[1] : <String, dynamic>{}),
                              const SizedBox(width: 4),
                              _podiumUser(1, top.isNotEmpty ? top[0] : <String, dynamic>{}),
                              const SizedBox(width: 4),
                              _podiumUser(3, top.length > 2 ? top[2] : <String, dynamic>{}),
                            ]),
                            const SizedBox(height: 13),
                            if (rest.isNotEmpty)
                              ...rest.asMap().entries.map((e) => _userRow(e.key, e.value)),
                          ])),
            ),
            if (_category != 'room') _myRankPanel(),
          ])),
        ]),
      ),
    );
  }

}

// ============================================================
// MINDO GLOBAL ROOM RANKING
// Uses successful gift transactions recorded against each room.
// ============================================================
class GlobalRoomRankingScreen extends StatefulWidget {
  final String token;
  final bool embedded;
  const GlobalRoomRankingScreen({
    super.key,
    required this.token,
    this.embedded = false,
  });

  @override
  State<GlobalRoomRankingScreen> createState() => _GlobalRoomRankingScreenState();
}

class _GlobalRoomRankingScreenState extends State<GlobalRoomRankingScreen> {
  static const Color _gold = Color(0xFFFFD76A);
  static const Color _deep = Color(0xFF190B23);
  String _period = 'daily';
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _ranking = [];
  DateTime? _periodEnd;
  static final Map<String, List<Map<String, dynamic>>> _roomRankingCache = {};
  static final Map<String, DateTime?> _roomPeriodEndCache = {};
  int _roomLoadRequestId = 0;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  @override
  void initState() {
    super.initState();
    _load();
    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _updateCountdown(),
    );
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  void _updateCountdown() {
    final end = _periodEnd;
    if (end == null || !mounted) return;
    final next = end.difference(DateTime.now());
    final remaining = next.isNegative ? Duration.zero : next;
    if (remaining.inSeconds != _remaining.inSeconds) {
      setState(() => _remaining = remaining);
    }
  }

  String _countdownText() {
    final days = _remaining.inDays;
    final hours = _remaining.inHours.remainder(24).toString().padLeft(2, '0');
    final minutes = _remaining.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = _remaining.inSeconds.remainder(60).toString().padLeft(2, '0');
    return days > 0 ? '${days}d  $hours:$minutes:$seconds' : '$hours:$minutes:$seconds';
  }

  Future<void> _load() async {
    final requestId = ++_roomLoadRequestId;
    final cacheKey = _period;
    final cached = _roomRankingCache[cacheKey];
    final hasCachedData = cached != null;

    if (mounted) {
      setState(() {
        _error = null;
        if (hasCachedData) {
          _ranking = List<Map<String, dynamic>>.from(cached);
          _periodEnd = _roomPeriodEndCache[cacheKey];
          _loading = false;
        } else {
          _loading = true;
        }
      });
    }

    try {
      final result = await api.getGlobalRoomRanking(widget.token, cacheKey);
      final raw = result['ranking'] ?? result['rooms'] ?? [];
      final list = raw is List
          ? raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
          : <Map<String, dynamic>>[];
      list.sort((a, b) => _coins(b).compareTo(_coins(a)));
      final endRaw = result['period_end']?.toString();
      final periodEnd = endRaw == null
          ? null
          : DateTime.tryParse(endRaw)?.toLocal();
      final limited = list.take(30).toList();

      _roomRankingCache[cacheKey] = limited;
      _roomPeriodEndCache[cacheKey] = periodEnd;

      if (!mounted || requestId != _roomLoadRequestId) return;
      setState(() {
        _ranking = limited;
        _periodEnd = periodEnd;
        _loading = false;
        _error = null;
      });
      _updateCountdown();
    } catch (e) {
      if (!mounted || requestId != _roomLoadRequestId) return;
      setState(() {
        _error = hasCachedData
            ? null
            : e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  int _coins(Map<String, dynamic> room) {
    final value = room['total_coins'] ?? room['coins_sent'] ?? 0;
    return value is num ? value.toInt() : int.tryParse(value.toString()) ?? 0;
  }

  String _compact(int value) {
    if (value >= 1000000) return '${(value / 1000000).toStringAsFixed(value % 1000000 == 0 ? 0 : 1)}M';
    if (value >= 1000) return '${(value / 1000).toStringAsFixed(value % 1000 == 0 ? 0 : 1)}K';
    return value.toString();
  }

  Widget _periodButton(String label, String value) {
    final selected = _period == value;
    return Expanded(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (_period == value) return;
          setState(() => _period = value);
          _load();
        },
        child: Container(
          margin: const EdgeInsets.all(2),
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 3),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [Color(0xFFFFF0A8), Color(0xFFFFC12F), Color(0xFFE98716)],
                  )
                : null,
            color: selected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(40),
            border: selected
                ? Border.all(color: const Color(0xFFFFF4C9), width: 1)
                : null,
            boxShadow: selected
                ? const [BoxShadow(color: Color(0x99FFB52E), blurRadius: 12, spreadRadius: 1)]
                : const [],
          ),
          alignment: Alignment.center,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              label,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: selected ? const Color(0xFF48200A) : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: 12,
                letterSpacing: .3,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _roomPeriodSegmentShell({required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: const Color(0x5525132E),
        borderRadius: BorderRadius.circular(50),
        border: Border.all(color: const Color(0xFFFFC84A), width: 1.2),
        boxShadow: const [
          BoxShadow(color: Color(0x665E19A8), blurRadius: 13, spreadRadius: 1),
          BoxShadow(color: Color(0x44FFB52E), blurRadius: 7),
        ],
      ),
      child: child,
    );
  }

  Widget _roomCover(Map<String, dynamic> room, {double size = 54}) {
    final url = (room['cover_image_url'] ?? '').toString();
    return Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(2),
      decoration: const BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          colors: [Color(0xFFFFE7A0), Color(0xFFFFB52E), Color(0xFFFF65B7)],
        ),
      ),
      child: ClipOval(
        child: url.isNotEmpty
            ? Image.network(
                url,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Container(
                  color: const Color(0xFF3A1015),
                  alignment: Alignment.center,
                  child: const Icon(Icons.mic_rounded, color: Colors.white, size: 24),
                ),
              )
            : Container(
                color: const Color(0xFF3A1015),
                alignment: Alignment.center,
                child: const Icon(Icons.mic_rounded, color: Colors.white, size: 24),
              ),
      ),
    );
  }

  void _openRoom(Map<String, dynamic> room) {
    final id = (room['id'] ?? '').toString();
    if (id.isEmpty) return;
    Navigator.push(context, MaterialPageRoute(builder: (_) => VoiceRoomScreen(
      token: widget.token,
      roomId: id,
      ownerPublicUid: (room['owner_public_uid'] ?? '').toString(),
      roomName: (room['name'] ?? 'Voice Room').toString(),
      coverImageUrl: (room['cover_image_url'] ?? '').toString().isEmpty ? null : room['cover_image_url'].toString(),
      seatCount: int.tryParse(room['seat_count']?.toString() ?? '') ?? 10,
    )));
  }

  Widget _roomTopThree(List<Map<String, dynamic>> top) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = width * 941 / 1671;

        Widget avatar(int rank, Map<String, dynamic> room) {
          // Keep the existing Room podium DP positions and apply only the
          // requested per-frame fine adjustments across Daily, Weekly, Monthly.
          final baseLeftFactor = rank == 1 ? .377 : rank == 2 ? .063 : .748;
          final baseTopFactor = rank == 1 ? .228 : rank == 2 ? .300 : .300;
          final baseSizeFactor = rank == 1 ? .234 : .180;

          // Global Ranking > Room Ranking only: retain the existing
          // horizontal and vertical adjustments across Daily, Weekly, Monthly.
          final leftFactor = baseLeftFactor + .015;
          final topFactor = baseTopFactor - .003 - .03 + (rank == 3 ? .02 : 0.0);
          // Apply the new per-frame size adjustments to the current DP sizes:
          // Frame 1: 2% smaller; Frame 2: 1.5% smaller; Frame 3: 1.5% smaller.
          final frameSizeAdjustment = rank == 1 ? .98 : .985;
          final sizeFactor = baseSizeFactor * .95 * .975 * frameSizeAdjustment;
          final size = width * sizeFactor;
          return Positioned(
            left: width * leftFactor,
            top: height * topFactor,
            width: size,
            height: size,
            child: GestureDetector(
              onTap: () => _openRoom(room),
              child: ClipOval(
                child: (room['cover_image_url'] ?? '').toString().isNotEmpty
                    ? Image.network(
                        room['cover_image_url'].toString(),
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Container(
                          color: const Color(0xFF351018),
                          alignment: Alignment.center,
                          child: const Icon(Icons.mic_rounded, color: Colors.white),
                        ),
                      )
                    : Container(
                        color: const Color(0xFF351018),
                        alignment: Alignment.center,
                        child: const Icon(Icons.mic_rounded, color: Colors.white),
                      ),
              ),
            ),
          );
        }

        Widget nameBar(int rank, Map<String, dynamic> room) {
          final left = rank == 1 ? .353 : rank == 2 ? .039 : .734;
          final barWidth = rank == 1 ? .285 : .234;
          return Positioned(
            left: width * left,
            // Align the name text to the visual center of the frame's name bar.
            top: height * (rank == 1 ? .660 : .665), // Frame 1 name moved up by 1.5%
            width: width * barWidth,
            height: height * .080,
            child: SizedBox.expand(
              child: Align(
                alignment: Alignment.center,
                child: RoomCoverMarqueeRainbowText(
                  text: (room['name'] ?? 'Voice Room').toString(),
                  fontSize: 13,
                  fontWeight: FontWeight.w900,
                  scrollPixelsPerSecond: 27,
                  startPause: const Duration(seconds: 2),
                  alignStart: false,
                ),
              ),
            ),
          );
        }

        Widget coinValue(int rank, Map<String, dynamic> room) {
          // Center the coin amount horizontally and vertically in the coin bar.
          final left = rank == 1 ? .353 : rank == 2 ? .045 : .738;
          final valueWidth = rank == 1 ? .285 : .225;
          return Positioned(
            left: width * left,
            top: height * (rank == 1 ? .770 : .745), // Global Room Ranking: all three coin values moved down by 1%
            width: width * valueWidth,
            height: height * .085,
            child: SizedBox.expand(
              child: Align(
                alignment: Alignment.center,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    _compact(_coins(room)),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    style: const TextStyle(
                      color: Color(0xFFFFE08A),
                      fontSize: 11.5,
                      fontWeight: FontWeight.w900,
                    ),
                  ),
                ),
              ),
            ),
          );
        }

        return SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              // Avatars sit behind the transparent circular openings in the frame sheet.
              for (var i = 0; i < top.length && i < 3; i++)
                avatar(i + 1, top[i]),
              Positioned.fill(
                child: Image.asset(
                  'assets/ranking/room/room_ranking_frames.png',
                  fit: BoxFit.fill,
                  errorBuilder: (_, __, ___) => const SizedBox.shrink(),
                ),
              ),
              for (var i = 0; i < top.length && i < 3; i++) ...[
                nameBar(i + 1, top[i]),
                coinValue(i + 1, top[i]),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _roomRow(int index, Map<String, dynamic> room) {
    final rank = index + 4;
    return GestureDetector(
      onTap: () => _openRoom(room),
      child: Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
        decoration: BoxDecoration(
          // Match the semi-transparent gold-outlined 4–30 rows used by Wealth/Charm.
          gradient: const LinearGradient(
            colors: [Color(0x66794B20), Color(0x804A2A12), Color(0x66794B20)],
          ),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0x99F5C66A), width: 1),
        ),
        child: Row(
          children: [
            SizedBox(
              width: 27,
              child: Text(
                '$rank',
                textAlign: TextAlign.center,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 18,
                  fontWeight: FontWeight.w900,
                ),
              ),
            ),
            const SizedBox(width: 7),
            GestureDetector(
              onTap: () => _openRoom(room),
              child: _roomCover(room, size: 49),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Center(
                child: RoomCoverMarqueeRainbowText(
                  text: (room['name'] ?? 'Voice Room').toString(),
                  fontSize: 13,
                  fontWeight: FontWeight.w900,
                  scrollPixelsPerSecond: 27,
                  startPause: const Duration(seconds: 2),
                  alignStart: true,
                ),
              ),
            ),
            Image.asset(
              'assets/mindo_coin.png',
              width: 16,
              height: 16,
              fit: BoxFit.contain,
            ),
            const SizedBox(width: 4),
            Text(
              _compact(_coins(room)),
              style: const TextStyle(
                color: Color(0xFFFFE08A),
                fontWeight: FontWeight.w900,
                fontSize: 13,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final top = _ranking.take(3).toList();
    final rest = _ranking.length > 3 ? _ranking.skip(3).take(27).toList() : <Map<String, dynamic>>[];

    return Scaffold(
      backgroundColor: const Color(0xFF26060B),
      appBar: widget.embedded
          ? null
          : AppBar(
              backgroundColor: const Color(0xAA26060B),
              foregroundColor: _gold,
              elevation: 0,
              centerTitle: true,
              title: const Text(
                'ROOM RANKING',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 17,
                  fontWeight: FontWeight.w900,
                  letterSpacing: 1.1,
                ),
              ),
            ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          Image.asset(
            'assets/ranking/room/room_ranking_background.png',
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0xFF650B12), Color(0xFF26060B), Color(0xFF130509)],
                ),
              ),
            ),
          ),
          Container(color: Colors.black.withOpacity(.06)),
          SafeArea(
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 7, 14, 3),
                  child: _roomPeriodSegmentShell(
                    child: Row(
                      children: [
                        _periodButton('DAILY', 'daily'),
                        _periodButton('WEEKLY', 'weekly'),
                        _periodButton('MONTHLY', 'monthly'),
                      ],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xE6210F06),
                      borderRadius: BorderRadius.circular(22),
                      border: Border.all(color: const Color(0xFFFFC84A), width: 1.2),
                    ),
                    child: Text(
                      '◷  ENDS IN  ${_countdownText()}',
                      style: const TextStyle(
                        color: Color(0xFFFFE7A0),
                        fontWeight: FontWeight.w900,
                        fontSize: 11,
                      ),
                    ),
                  ),
                ),
                Expanded(
                  child: _loading
                      ? const Center(child: CircularProgressIndicator(color: _gold))
                      : _error != null
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    const Icon(Icons.emoji_events_rounded, color: _gold, size: 48),
                                    const SizedBox(height: 12),
                                    const Text(
                                      'Room ranking could not be loaded.',
                                      textAlign: TextAlign.center,
                                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                                    ),
                                    const SizedBox(height: 8),
                                    Text(
                                      _error!,
                                      textAlign: TextAlign.center,
                                      style: const TextStyle(color: Colors.white70, fontSize: 11),
                                    ),
                                    const SizedBox(height: 14),
                                    OutlinedButton.icon(
                                      onPressed: _load,
                                      icon: const Icon(Icons.refresh),
                                      label: const Text('Retry'),
                                    ),
                                  ],
                                ),
                              ),
                            )
                          : _ranking.isEmpty
                              ? const Center(
                                  child: Text(
                                    'No room ranking activity for this period yet.',
                                    style: TextStyle(color: Colors.white70),
                                  ),
                                )
                              : LayoutBuilder(
                                  builder: (context, constraints) {
                                    final frameHeight = constraints.maxWidth * 942 / 1670;
                                    return Stack(
                                      children: [
                                        // Rank 4–30 scrolls only in the clipped area below Top 3.
                                        // Rows can no longer paint through transparent parts of the podium frames.
                                        Positioned(
                                          top: frameHeight,
                                          left: 0,
                                          right: 0,
                                          bottom: 0,
                                          child: ClipRect(
                                            child: RefreshIndicator(
                                              color: _gold,
                                              onRefresh: _load,
                                              child: ListView.builder(
                                                padding: const EdgeInsets.fromLTRB(13, 0, 13, 20),
                                                itemCount: rest.length,
                                                itemBuilder: (_, index) => _roomRow(index, rest[index]),
                                              ),
                                            ),
                                          ),
                                        ),
                                        Positioned(
                                          top: 0,
                                          left: 0,
                                          right: 0,
                                          child: _roomTopThree(top),
                                        ),
                                      ],
                                    );
                                  },
                                ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// ============================================================
// MINDO ROOM WEALTH & CHARM RANKING
// Ranking data is loaded from the room-scoped backend endpoint.
// ============================================================

class RoomRankingScreen extends StatefulWidget {
  final String token;
  final String roomId;
  final String roomName;
  final void Function(Map<String, dynamic> member)? onOpenMiniProfile;

  const RoomRankingScreen({
    super.key,
    required this.token,
    required this.roomId,
    required this.roomName,
    this.onOpenMiniProfile,
  });

  @override
  State<RoomRankingScreen> createState() => _RoomRankingScreenState();
}

class _RoomRankingScreenState extends State<RoomRankingScreen> {
  String _category = 'wealth';
  String _period = 'daily';
  bool _loading = true;
  String? _error;
  List<Map<String, dynamic>> _ranking = [];
  Map<String, dynamic>? _myRankUser;
  int? _myRankPosition;
  DateTime? _periodEnd;
  Timer? _countdownTimer;
  Duration _remaining = Duration.zero;

  static const Color _gold = Color(0xFFFFD76A);
  static const Color _deep = Color(0xFF190B23);

  @override
  void initState() {
    super.initState();
    _loadRanking();
    _countdownTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => _updateRoomCountdown(),
    );
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  DateTime _fallbackPeriodEnd() {
    final now = DateTime.now();
    if (_period == 'daily') {
      return DateTime(now.year, now.month, now.day + 1);
    }
    if (_period == 'weekly') {
      final daysUntilMonday = 8 - now.weekday;
      return DateTime(now.year, now.month, now.day + daysUntilMonday);
    }
    return DateTime(now.year, now.month + 1, 1);
  }

  void _updateRoomCountdown() {
    if (!mounted) return;
    final end = _periodEnd ?? _fallbackPeriodEnd();
    final difference = end.difference(DateTime.now());
    final next = difference.isNegative ? Duration.zero : difference;
    if (next.inSeconds != _remaining.inSeconds) {
      setState(() => _remaining = next);
    }
  }

  String _roomCountdownText() {
    final days = _remaining.inDays;
    final hours = _remaining.inHours.remainder(24).toString().padLeft(2, '0');
    final minutes = _remaining.inMinutes.remainder(60).toString().padLeft(2, '0');
    final seconds = _remaining.inSeconds.remainder(60).toString().padLeft(2, '0');
    return days > 0 ? '${days}d  $hours:$minutes:$seconds' : '$hours:$minutes:$seconds';
  }

  Future<void> _loadRanking() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final result = await api.getRoomRanking(
        widget.token, widget.roomId, _category, _period,
      );
      final raw = result['ranking'] ?? result['users'] ?? result['items'] ?? [];
      final endRaw = result['period_end']?.toString();
      final parsedEnd = endRaw == null ? null : DateTime.tryParse(endRaw)?.toLocal();
      final myRankRaw = result['my_rank'] ?? result['myRank'] ??
          result['current_user_rank'] ?? result['my_ranking'];
      final currentUserRaw = result['current_user'] ?? result['me'] ?? result['my_user'];
      Map<String, dynamic>? parsedMyRankUser;
      int? parsedMyRankPosition;
      if (myRankRaw is Map) {
        parsedMyRankUser = Map<String, dynamic>.from(myRankRaw);
        final rankValue = parsedMyRankUser['rank'] ??
            parsedMyRankUser['position'] ?? parsedMyRankUser['rank_number'];
        parsedMyRankPosition = rankValue is num
            ? rankValue.toInt()
            : int.tryParse(rankValue?.toString() ?? '');
      } else if (myRankRaw != null) {
        parsedMyRankPosition = myRankRaw is num
            ? myRankRaw.toInt()
            : int.tryParse(myRankRaw.toString());
      }
      if (currentUserRaw is Map) {
        parsedMyRankUser ??= Map<String, dynamic>.from(currentUserRaw);
      }
      final list = raw is List
          ? raw.whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList()
          : <Map<String, dynamic>>[];
      list.sort((a, b) => _coins(b).compareTo(_coins(a)));
      if (!mounted) return;
      setState(() {
        _ranking = list.take(30).toList();
        _myRankUser = parsedMyRankUser;
        _myRankPosition = parsedMyRankPosition;
        _periodEnd = parsedEnd ?? _fallbackPeriodEnd();
        _loading = false;
      });
      _updateRoomCountdown();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  int _coins(Map<String, dynamic> user) {
    // The room-ranking API returns total_coins for both categories.
    // For Charm, the backend sums successful gifts received (receiver_id).
    final raw = _category == 'charm'
        ? (user['total_coins'] ??
            user['total_charm'] ??
            user['total_charm_points'] ??
            user['charm_points'] ??
            user['charm'] ??
            user['charm_total'] ??
            0)
        : (user['total_coins'] ?? user['coins'] ?? user['coin_amount'] ?? 0);
    return raw is num ? raw.toInt() : int.tryParse(raw.toString()) ?? 0;
  }

  String _name(Map<String, dynamic> user) {
    final display = user['display_name']?.toString().trim() ?? '';
    if (display.isNotEmpty) return display;
    final username = user['username']?.toString().trim() ?? '';
    return username.isNotEmpty ? username : 'MINDO User';
  }

  String _avatar(Map<String, dynamic> user) =>
      (user['avatar_url'] ?? '').toString();

  String _uid(Map<String, dynamic> user) =>
      (user['public_uid'] ?? user['uid'] ?? user['id'] ?? '—').toString();

  void _openProfile(Map<String, dynamic> user) {
    final id = (user['id'] ?? user['user_id'] ?? '').toString();
    if (id.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('User profile ID is unavailable.')),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => PublicProfileScreen(
          user: {
            ...user,
            'id': id,
            'username': user['username'] ?? _name(user),
            'public_uid': user['public_uid'] ?? user['uid'],
          },
          token: widget.token,
        ),
      ),
    );
  }

  Widget _periodButton(String label, String value) {
    final selected = _period == value;
    return Expanded(
      child: GestureDetector(
        onTap: () {
          if (_period == value) return;
          setState(() => _period = value);
          _loadRanking();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(colors: [Color(0xFFFFB52E), Color(0xFFE66B19)])
                : null,
            color: selected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(50),
            border: Border.all(color: selected ? const Color(0xFFFFE4A0) : Colors.transparent),
            boxShadow: const [],
          ),
          child: Text(label, textAlign: TextAlign.center,
            style: TextStyle(color: selected ? const Color(0xFF401C0B) : Colors.white70,
              fontWeight: FontWeight.w900, letterSpacing: .5)),
        ),
      ),
    );
  }

  Widget _categoryButton(String title, String value) {
    final selected = _category == value;
    return Expanded(
      child: GestureDetector(
        onTap: () {
          if (_category == value) return;
          // Switch immediately: avoid the overlapping/double-color animation.
          setState(() => _category = value);
          _loadRanking();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 8),
          decoration: BoxDecoration(
            gradient: selected
                ? const LinearGradient(
                    colors: [Color(0xFFFFB52E), Color(0xFFE66B19)],
                  )
                : null,
            color: selected ? null : Colors.transparent,
            borderRadius: BorderRadius.circular(50),
            border: Border.all(
              color: selected ? const Color(0xFFFFE4A0) : Colors.transparent,
              width: 1.2,
            ),
            boxShadow: selected
                ? [BoxShadow(color: const Color(0xFFFFA52B).withOpacity(.22), blurRadius: 7)]
                : const [],
          ),
          child: Center(
            child: Text(
              title,
              style: TextStyle(
                color: selected ? const Color(0xFF401C0B) : Colors.white,
                fontWeight: FontWeight.w900,
                letterSpacing: 1,
                fontSize: 13,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _avatarTap(Map<String, dynamic> user, {double radius = 29}) {
    final url = _avatar(user);
    return GestureDetector(
      onTap: () {
        final callback = widget.onOpenMiniProfile;
        if (callback != null) {
          callback(user);
        } else {
          _openProfile(user);
        }
      },
      child: Container(
        padding: const EdgeInsets.all(2.5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const LinearGradient(colors: [_gold, Color(0xFFFF65B7), Color(0xFF9D70FF)]),
          boxShadow: [BoxShadow(color: _gold.withOpacity(.25), blurRadius: 10)],
        ),
        child: CircleAvatar(
          radius: radius,
          backgroundColor: const Color(0xFF50345D),
          backgroundImage: url.isNotEmpty ? NetworkImage(url) : null,
          child: url.isEmpty ? const Icon(Icons.person, color: Colors.white, size: 27) : null,
        ),
      ),
    );
  }

  Widget _roomTrophyPodium(List<Map<String, dynamic>> users) {
    if (users.isEmpty) return const SizedBox.shrink();

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final height = width * (_category == 'charm' ? 982 / 1602 : 941 / 1671);
        Widget profile(int index, double left, double top, double size) {
          if (index >= users.length) return const SizedBox.shrink();
          final user = users[index];
          final isPlaceholder = user['is_placeholder'] == true;
          return Positioned(
            left: width * left - size / 2,
            top: height * top - size / 2,
            width: size,
            height: size,
            child: isPlaceholder
                ? Container(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFFFFE9A8), width: 2),
                      boxShadow: const [
                        BoxShadow(color: Color(0x88FFD76A), blurRadius: 7, spreadRadius: 1),
                      ],
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: ClipOval(
                      child: Image.asset(
                        'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                        width: size,
                        height: size,
                        fit: BoxFit.cover,
                        errorBuilder: (context, error, stackTrace) => const ColoredBox(
                          color: Color(0xFF24122C),
                          child: Center(
                            child: Text('MINDO',
                              style: TextStyle(color: Color(0xFFFFD76A), fontWeight: FontWeight.w900, fontSize: 10)),
                          ),
                        ),
                      ),
                    ),
                  )
                : _avatarTap(user, radius: size / 2),
          );
        }

        Widget label(int index, double left, double top, double boxWidth,
            {required bool coins}) {
          if (index >= users.length) return const SizedBox.shrink();
          final user = users[index];
          return Positioned(
            left: width * left,
            top: height * top,
            width: width * boxWidth,
            height: height * (coins ? .105 : .105),
            child: Center(
              child: _category == 'charm' && !coins
                  ? RoomCoverMarqueeRainbowText(
                      text: user['is_placeholder'] == true ? '*******' : _name(user),
                      fontSize: 12,
                      fontWeight: FontWeight.w900,
                      scrollPixelsPerSecond: 27,
                      startPause: const Duration(seconds: 2),
                      alignStart: false,
                    )
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        user['is_placeholder'] == true
                            ? (coins ? '0' : '*******')
                            : (coins ? _coins(user).toString() : _name(user)),
                        maxLines: 1,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: coins ? const Color(0xFFFFE8A6) : Colors.white,
                          fontSize: coins ? 13 : 12,
                          fontWeight: FontWeight.w900,
                          shadows: const [
                            Shadow(color: Colors.black, blurRadius: 4),
                          ],
                        ),
                      ),
                    ),
            ),
          );
        }

        return SizedBox(
          width: width,
          height: height,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // Paint profile photos first so the decorative frame PNG stays in front.
              // Charm-only follow-up: Frame 2 and Frame 3 are each 0.5% larger
              // and shifted 0.5% upward; Frame 1 retains its existing size.
              // All changes remain isolated to Room Trophy Charm Ranking.
              profile(1, _category == 'charm' ? .161 : .151,
                  _category == 'charm' ? .450 : .475,
                  width * (_category == 'charm' ? .205 * .96 * .98 * .98 * .98 * .985 * .98 * 1.005 : .205 * .975)),
              profile(0, .500, _category == 'charm' ? .385 : .415,
                  width * (_category == 'charm' ? .245 * .96 * .98 * .98 * .98 * 1.01 : .245 * .985)),
              profile(2, _category == 'charm' ? .836 : .846,
                  _category == 'charm' ? .450 : .475,
                  width * (_category == 'charm' ? .205 * .96 * .98 * .98 * .98 * .985 * .98 * 1.005 : .205 * .975)),
              Image.asset(
                _category == 'charm'
                    ? 'assets/ranking/room_trophy_charm/room_trophy_charm_ranking.png'
                    : 'assets/ranking/room_trophy_wealth/room_trophy_wealth_ranking.png',
                fit: BoxFit.fill,
              ),
              // Name strips and coin strips are part of the supplied frame PNG.
              label(1, .055, _category == 'charm' ? .645 : .685, .195, coins: false),
              label(0, .365, _category == 'charm' ? .635 : .660, .270, coins: false),
              label(2, .755, _category == 'charm' ? .645 : .685, .195, coins: false),
              // Charm-only: all three coin values move 2% upward.
              label(1, .055, _category == 'charm' ? .735 : .765, .195, coins: true),
              label(0, .365, _category == 'charm' ? .735 : .765, .270, coins: true),
              label(2, .755, _category == 'charm' ? .735 : .765, .195, coins: true),
            ],
          ),
        );
      },
    );
  }

  Widget _rankingRow(int index, Map<String, dynamic> user) {
    final rank = index + 4;
    return Container(
      margin: const EdgeInsets.only(bottom: 9),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 10),
      decoration: BoxDecoration(
        gradient: const LinearGradient(colors: [Color(0xFF56331F), Color(0xFF2D1B24)]),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: const Color(0xFFFFD36A).withOpacity(.45)),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(.18), blurRadius: 7, offset: const Offset(0, 3))],
      ),
      child: Row(children: [
        SizedBox(width: 29, child: Text('$rank',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Color(0xFFFFD36A), fontWeight: FontWeight.w900, fontSize: 17))),
        const SizedBox(width: 9),
        _avatarTap(user, radius: 23),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_name(user), maxLines: 1, overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 13)),
          Text('ID: ${_uid(user)}', style: const TextStyle(color: Colors.white60, fontSize: 10)),
        ])),
        if (_category == 'charm')
          const Icon(Icons.favorite, color: Color(0xFFFF65B7), size: 17)
        else
          Image.asset('assets/mindo_coin.png', width: 17, height: 17, fit: BoxFit.contain),
        const SizedBox(width: 4),
        Text(_coins(user).toString(), style: const TextStyle(color: Color(0xFFFFE39A), fontWeight: FontWeight.w900, fontSize: 12)),
      ]),
    );
  }

  Widget _myRankBar() {
    final user = _myRankUser ?? <String, dynamic>{};
    final rankText = _myRankPosition == null || _myRankPosition! <= 0
        ? '—'
        : _myRankPosition.toString();
    final name = user.isEmpty ? 'MY RANK' : _name(user);
    final avatarUrl = user.isEmpty ? '' : _avatar(user);
    final coinValue = user.isEmpty ? 0 : _coins(user);

    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(13, 7, 13, 10),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xE62B1308),
          borderRadius: BorderRadius.circular(22),
          border: Border.all(color: _gold, width: 1.7),
          boxShadow: [
            BoxShadow(color: _gold.withOpacity(.18), blurRadius: 10),
            const BoxShadow(color: Colors.black26, blurRadius: 7, offset: Offset(0, 3)),
          ],
        ),
        child: Row(children: [
          SizedBox(
            width: 30,
            child: Text(rankText,
              textAlign: TextAlign.center,
              style: const TextStyle(color: _gold, fontSize: 18, fontWeight: FontWeight.w900)),
          ),
          const SizedBox(width: 8),
          if (user.isNotEmpty)
            _avatarTap(user, radius: 19)
          else
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(color: _gold, width: 1.5),
              ),
              child: ClipOval(
                child: Image.asset(
                  'assets/ChatGPT Image Oct 8, 2026, 11_35_07 PM.png',
                  fit: BoxFit.cover,
                  errorBuilder: (_, __, ___) => const Icon(Icons.person, color: _gold),
                ),
              ),
            ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 13)),
          ),
          if (_category == 'charm')
            const Icon(Icons.favorite, color: Color(0xFFFF65B7), size: 19)
          else
            Image.asset('assets/mindo_coin.png', width: 19, height: 19, fit: BoxFit.contain),
          const SizedBox(width: 5),
          Text(coinValue.toString(),
            style: const TextStyle(color: Color(0xFFFFE39A), fontWeight: FontWeight.w900, fontSize: 13)),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final topThree = _ranking.take(3).toList();
    final displayTopThree = List<Map<String, dynamic>>.generate(
      3,
      (index) => index < topThree.length
          ? topThree[index]
          : <String, dynamic>{'is_placeholder': true, 'total_coins': 0},
    );
    final rest = _ranking.length > 3 ? _ranking.skip(3).take(27).toList() : <Map<String, dynamic>>[];

    return Scaffold(
      backgroundColor: _deep,
      appBar: AppBar(
        backgroundColor: _deep,
        foregroundColor: _gold,
        elevation: 0,
        title: Text(_category == 'charm' ? 'CHARM RANKING' : 'WEALTH RANKING',
          style: const TextStyle(fontWeight: FontWeight.w900, letterSpacing: 1.2, fontSize: 17)),
        centerTitle: true,
      ),
      body: Container(
        width: double.infinity,
        height: double.infinity,
        decoration: BoxDecoration(
          color: const Color(0xFF080609),
          image: DecorationImage(
            image: AssetImage(
              _category == 'charm'
                  ? 'assets/ranking/room_trophy_charm/room_trophy_charm_ranking_background.png'
                  : 'assets/ranking/room_trophy_wealth/room_trophy_wealth_ranking_background.png',
            ),
            fit: BoxFit.cover,
            alignment: Alignment.topCenter,
          ),
        ),
        child: Column(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: const Color(0x5525132E),
                borderRadius: BorderRadius.circular(50),
                border: Border.all(color: _gold, width: 1.4),
                boxShadow: [BoxShadow(color: _gold.withOpacity(.16), blurRadius: 10)],
              ),
              child: Row(children: [
                _categoryButton('WEALTH', 'wealth'),
                const SizedBox(width: 4),
                _categoryButton('CHARM', 'charm'),
              ]),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
            child: Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: const Color(0x5525132E),
                borderRadius: BorderRadius.circular(50),
                border: Border.all(color: _gold, width: 1.2),
                boxShadow: [BoxShadow(color: _gold.withOpacity(.10), blurRadius: 7)],
              ),
              child: Row(children: [
                _periodButton('DAILY', 'daily'),
                const SizedBox(width: 3),
                _periodButton('WEEKLY', 'weekly'),
                const SizedBox(width: 3),
                _periodButton('MONTHLY', 'monthly'),
              ]),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 1, bottom: 7),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xE6210F06),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: _gold, width: 1.2),
              ),
              child: Text(
                '◷  ENDS IN  ${_roomCountdownText()}',
                style: const TextStyle(color: Color(0xFFFFE7A0), fontWeight: FontWeight.w900, fontSize: 11),
              ),
            ),
          ),
          Expanded(
            child: _loading
                ? const Center(child: CircularProgressIndicator(color: _gold))
                : _error != null
                    ? Center(child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          const Icon(Icons.emoji_events_rounded, color: _gold, size: 54),
                          const SizedBox(height: 12),
                          const Text('Ranking data is not available yet.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                          const SizedBox(height: 8),
                          Text(_error!, textAlign: TextAlign.center,
                            style: const TextStyle(color: Colors.white60, fontSize: 11)),
                          const SizedBox(height: 14),
                          OutlinedButton.icon(
                            onPressed: _loadRanking,
                            icon: const Icon(Icons.refresh),
                            label: const Text('Retry'),
                          ),
                        ]),
                      ))
                    : LayoutBuilder(
                        builder: (context, constraints) {
                          final podiumHeight = constraints.maxWidth * (_category == 'charm' ? 982 / 1602 : 941 / 1671);
                          return Stack(
                            clipBehavior: Clip.hardEdge,
                            children: [
                              // Rank 4–30 scroll underneath the fixed Top 3 podium.
                              Positioned.fill(
                                child: ListView.builder(
                                  padding: EdgeInsets.fromLTRB(
                                    13,
                                    podiumHeight + 10,
                                    13,
                                    14,
                                  ),
                                  itemCount: rest.length,
                                  itemBuilder: (context, index) =>
                                      _rankingRow(index, rest[index]),
                                ),
                              ),
                              // Fixed Top 3 foreground: list rows pass behind this layer.
                              Positioned(
                                left: 13,
                                right: 13,
                                top: 0,
                                child: _roomTrophyPodium(displayTopThree),
                              ),
                            ],
                          );
                        },
                      ),
          ),
          _myRankBar(),
        ]),
      ),
    );
  }
}
