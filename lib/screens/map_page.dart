import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show pi, sin, min, max, cos, sqrt, pow, Random;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pdfx/pdfx.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:geolocator/geolocator.dart';
import 'package:http/http.dart' as http;
import 'package:latlong2/latlong.dart';

import '../app_globals.dart';
import '../models/hotspot_info.dart';
import '../painters/painters.dart';
import '../providers/mbtiles_provider.dart';
import '../providers/arcgis_export_tile_provider.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:flutter_compass/flutter_compass.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/auth_service.dart';
import '../services/web_db.dart';
import '../services/connectivity_service.dart';
import '../services/geo_service.dart';
import '../services/groupe_service.dart';
import '../services/premium_service.dart';
import '../services/territoire_service.dart';
import '../services/satellite_cache_service.dart';
import '../services/road_service.dart';
import 'aide_page.dart';
import '../widgets/coach_mark_overlay.dart';
import '../widgets/hotspot_detail_sheet.dart';
import '../widgets/map_controls.dart';
import '../widgets/scale_bar.dart';
import 'about_page.dart';
import 'premium_page.dart';
import 'chat_page.dart';
import 'login_page.dart';
import 'meteo_page.dart';
import 'navigation_page.dart';
import 'territoire_download_page.dart';
import 'suivis_page.dart';

// ─────────────────────────────────────────────────────────────────────────────
// Types d'observation disponibles
// ─────────────────────────────────────────────────────────────────────────────
const _mapboxToken = String.fromEnvironment('MAPBOX_TOKEN');

const _typesObservation = [
  ('', 'Frottage'),
  ('💧', 'Souille'),
  ('👣', 'Traces'),
  ('📷', 'Caméra'),
  ('💩', 'Crottes'),
  ('🌿', 'Cache'),
  ('🍃', 'Broutage'),
  ('', 'Orignal'),
  ('', 'Camion'),
  ('', 'Saline'),
  ('', 'Chalet'),
  ('🌊', 'Point d\'eau'),
  ('📍', 'Point divers'),
  ('📶', 'Réseau cellulaire'),
  ('🪤', 'Fausse souille'),
  ('📣', 'Endroit pour calls'),
  ('🥾', 'Sentier'),
];

// ─────────────────────────────────────────────────────────────────────────────
// MapPage
// ─────────────────────────────────────────────────────────────────────────────
class _PdfLayerData {
  final String id;
  final String name;
  final String imagePath;
  // Coins réels de la page entière (pour RotatedOverlayImage)
  final double tlLat, tlLon; // top-left
  final double blLat, blLon; // bottom-left
  final double brLat, brLon; // bottom-right
  double opacity;
  bool visible;

  _PdfLayerData({
    required this.id, required this.name, required this.imagePath,
    required this.tlLat, required this.tlLon,
    required this.blLat, required this.blLon,
    required this.brLat, required this.brLon,
    this.opacity = 0.7, this.visible = true,
  });

  Map<String, dynamic> toJson() => {
    'id': id, 'name': name, 'imagePath': imagePath,
    'tlLat': tlLat, 'tlLon': tlLon,
    'blLat': blLat, 'blLon': blLon,
    'brLat': brLat, 'brLon': brLon,
    'opacity': opacity, 'visible': visible,
  };

  static _PdfLayerData fromJson(Map<String, dynamic> j) => _PdfLayerData(
    id: j['id'], name: j['name'], imagePath: j['imagePath'],
    tlLat: (j['tlLat'] ?? 0.0).toDouble(), tlLon: (j['tlLon'] ?? 0.0).toDouble(),
    blLat: (j['blLat'] ?? 0.0).toDouble(), blLon: (j['blLon'] ?? 0.0).toDouble(),
    brLat: (j['brLat'] ?? 0.0).toDouble(), brLon: (j['brLon'] ?? 0.0).toDouble(),
    opacity: (j['opacity'] ?? 0.7).toDouble(),
    visible: j['visible'] ?? true,
  );
}

class MapPage extends StatefulWidget {
  const MapPage({super.key});

  @override
  State<MapPage> createState() => _MapPageState();
}

class _MapPageState extends State<MapPage> with TickerProviderStateMixin, WidgetsBindingObserver {
  static const double _opacity = 0.7;

  // ── Cache tuiles (session) ──

  // ── Carte ──
  final MapController _mapController = MapController();
  double _mapZoom = 13.0;
  double _mapLat = 48.2917;
  bool _satellite = false;
  String _satSource = 'esri'; // 'mern' | 'esri' | 'sentinel' | 'topo'
  int _mernTileErrors = 0;
  bool _showLayerPanel = false;
  bool _showTerresPrivees = false;
  bool _cadastreLoading = false;
  bool _showTWI = false;
  double _twiOpacity = 0.6;

  List<_PdfLayerData> _pdfLayers = [];

  // ── Téléchargement de zone ──
  bool _downloadingZone = false;
  String _zoneStatus = '';
  double? _zoneProgress; // null = indéterminé

  // ── GPS / vent ──
  LatLng _currentPosition = const LatLng(48.2917, -71.322);
  bool _hasGpsPosition = false;
  bool _loading = false;
  bool _followingLocation = true; // false dès que l'utilisateur pan manuellement

  // ── Chat non lu ──
  int _unreadMessages = 0;
  StreamSubscription? _chatSub;
  Timestamp? _lastSeenMsgTs;
  bool _chatInitialized = false;
  double? _windDeg;
  double? _windSpeed;
  bool _windCached = false;
  StreamSubscription<Position>? _positionStream;
  StreamSubscription<CompassEvent>? _compassSub;
  bool _headingUp = false;
  double _gpsHeading = 0;
  double _gpsSpeed = 0;
  double _compassHeading = 0;
  Timer? _locationTimer;
  DateTime? _lastStreamUpdate;

  // ── Polygones écoforestiers ──
  List<Polygon> _polygonsCache = [];
  List<Map<String, dynamic>> _polygonLabels = [];

  // ── Cadastre (terres privées) ──
  List<List<LatLng>> _cadastreRings = [];
  List<String> _cadastreNoLots = [];
  int? _selectedCadastreLot;
  bool _downloadingLotTerritoire = false;
  Set<String> _downloadedLotNoms = {};

  // ── Visibilité couches ──
  bool _mesObsVisible = true;
  bool _groupeObsVisible = true;
  bool _monTraceVisible = true;
  bool _tracesGroupeVisible = true;

  // ── Hotspots ──
  bool _showHotspots = false;
  List<LatLng> _hotspots = [];
  List<HotspotInfo> _hotspotInfos = [];
  List<HotspotInfo> _rawHotspots = [];
  Timer? _hotspotDebounce;

  // ── Carte écoforestière ──
  double _ecoOpacity = 0.7;
  bool _showPolygonLabels = true;
  int _maptilerErrors = 0;
  bool _useFallbackBasemap = false;

  // ── Chemins forestiers ──
  bool _showRoads = false;
  double _roadsOpacity = 0.7;
  List<_RoadSeg> _rawRoadSegs = [];
  List<Polyline> _roadPolylines = [];
  bool _roadsLoading = false;
  Timer? _roadsDebounce;

  // ── Parcours ──
  bool _showParcours = false;
  bool _parcoursBlocked = false;
  late AnimationController _layersGlowCtrl;
  late Animation<double> _layersGlowAnim;
  bool _loadingParcours = false;
  List<LatLng> _parcours = [];
  double _distanceParcours = 2.0;
  double _parcoursScore = 0;
  List<Map<String, dynamic>> _savedParcoursList = [];
  String? _activeSavedParcoursId;
  Future<Map<String, List<dynamic>>>? _osmWaterFuture;
  Map<String, List<dynamic>> _territoireWater = {'polys': [], 'lines': []};

  // ── Points épinglés ──
  List<Map<String, dynamic>> _pinnedPoints = [];
  List<Map<String, dynamic>> _groupePins = [];
  StreamSubscription? _groupePinsSub;
  LatLng? _coordPreview;

  // ── Mesure de distance ──
  bool _measuringMode = false;
  bool _useImperial = false;
  List<LatLng> _measurePoints = [];

  // ── Affût (pinch points) ──
  bool _showPinchPoints = false;
  bool _loadingPinch = false;
  List<Map<String, dynamic>> _pinchPoints = [];

  // ── Salines ──
  bool _showSalines = false;
  bool _loadingSalines = false;
  List<Map<String, dynamic>> _salines = [];

  bool _showSouilles = false;
  bool _loadingSouilles = false;
  bool _refreshingSouilles = false;
  List<Map<String, dynamic>> _souilleSpots = [];
  int _souilleGen = 0;
  int _salineGen = 0;

  bool _showCoach = false;

  // ── Tracé GPS ──
  bool _recording = false;
  List<LatLng> _trackPoints = [];
  final List<({String nom, DateTime date, List<LatLng> points})> _savedTracks = [];
  final List<String?> _savedTrackIds = [];

  // ── Observations terrain ──
  List<Map<String, dynamic>> _observations = [];
  int? _newObsIdx;
  OverlayEntry? _toastEntry;

  // ── Groupe ──
  List<Map<String, dynamic>> _obsGroupe = [];
  List<Map<String, dynamic>> _tracesGroupe = [];
  StreamSubscription? _obsGroupeSub;
  StreamSubscription? _tracesGroupeSub;
  String? _groupeId;
  String? _groupeNom;
  String? _monNom;
  bool _groupeActif = false;
  bool _partagePosition = false;
  bool _obsPartagees = false;
  bool _tracesPartages = false;
  List<MembreGroupe> _membres = [];
  StreamSubscription<List<MembreGroupe>>? _groupeStream;
  final Set<String> _chasseursMasques = {};

  // ── UI panels ──
  bool _showActionPanel = false;
  bool _showNavPanel = false;

  // ── Infra cache pour refresh silencieux ──
  List<List<double>> _pinchInfraCache = [];
  List<List<double>> _salineInfraCache = [];
  Timer? _pinchDebounce;
  Timer? _salineDebounce;
  Timer? _souilleDebounce;
  Timer? _zoomDebounce;
  Map<String, dynamic> _cachedGlobalSig = {};
  Map<String, dynamic> _cachedSouilleSignature = {};
  Timer? _gestureEndTimer;
  bool _isGesturing = false;
  final _satelliteTileProvider = SatelliteTileProvider();
  final _mbtilesTileProvider = MBTilesProvider();

  // ── Connectivité ──
  bool _isOnline = true;
  bool _showOfflineBanner = true;
  bool _showDownloadTip = true;
  bool _territoireCheckDone = false;
  StreamSubscription<bool>? _connectivitySub;

  // ─────────────────────────────────────────────────────────────────────────
  // Cycle de vie
  // ─────────────────────────────────────────────────────────────────────────
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _layersGlowCtrl = AnimationController(vsync: this, duration: const Duration(milliseconds: 450));
    _layersGlowAnim = Tween<double>(begin: 0, end: 1).animate(_layersGlowCtrl);
    _isOnline = ConnectivityService.isOnline;
    SatelliteCacheService.isOnline = _isOnline;
    _connectivitySub = ConnectivityService.onStatusChange.listen((online) {
      if (mounted) setState(() { _isOnline = online; if (!online) _showOfflineBanner = true; });
      SatelliteCacheService.isOnline = online;
      if (online) {
        _fetchWind();
        final uid = AuthService.uid;
        if (uid != null) _syncPendingObservations(uid);
      }
    });
    _initLocation();
    _compassSub = FlutterCompass.events?.listen((event) {
      final h = event.heading;
      if (h == null || !mounted) return;
      if (_headingUp) _mapController.rotate(-h);
      setState(() => _compassHeading = h);
    });
    _fetchWind();
    PremiumService.load();
    Future.delayed(const Duration(seconds: 1), _reloadTerritoire);
    _loadObservations();
    _loadTracks();
    _loadGroupePrefs();
    _loadPins();
    _loadPdfLayers();
    _loadSavedParcours();
    requestPersistentStorage();
    SharedPreferences.getInstance().then((p) {
      if (mounted) setState(() => _useImperial = p.getBool('use_imperial') ?? false);
    });
    Future.delayed(const Duration(milliseconds: 800), () async {
      if (!mounted) return;
      final show = await CoachMarkOverlay.shouldShow();
      if (mounted && show) setState(() {
        _showCoach = true;
        _showActionPanel = true;
        _showNavPanel = true;
      });
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (CoachMarkOverlay.pendingShow && !_showCoach) {
      CoachMarkOverlay.pendingShow = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {
          _showCoach = true;
          _showActionPanel = true;
          _showNavPanel = true;
        });
      });
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      if (_positionStream == null) _initLocation();
    }
  }

  void _restartAndroidTimer() {
    _locationTimer?.cancel();
    _locationTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
      final last = _lastStreamUpdate;
      if (last != null && DateTime.now().difference(last).inSeconds < 2) return;
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
        );
        if (!mounted) return;
        final p = LatLng(pos.latitude, pos.longitude);
        setState(() {
          _currentPosition = p;
          _hasGpsPosition = true;
          if (_recording) _trackPoints.add(p);
          if (_showHotspots) _hotspots = _computeHotspots();
        });
        if (_followingLocation || _recording) _mapController.move(p, _mapZoom);
        if (_groupeActif && _partagePosition && _groupeId != null && _monNom != null) {
          GroupeService.publierPosition(groupeId: _groupeId!, nom: _monNom!, position: p);
        }
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _positionStream?.cancel();
    _locationTimer?.cancel();
    _chatSub?.cancel();
    _groupeStream?.cancel();
    _obsGroupeSub?.cancel();
    _tracesGroupeSub?.cancel();
    _groupePinsSub?.cancel();
    _hotspotDebounce?.cancel();
    _pinchDebounce?.cancel();
    _salineDebounce?.cancel();
    _souilleDebounce?.cancel();
    _zoomDebounce?.cancel();
    _gestureEndTimer?.cancel();
    _compassSub?.cancel();
    _connectivitySub?.cancel();
    if (_groupeActif && _groupeId != null && _monNom != null) {
      GroupeService.quitter(_groupeId!, _monNom!);
    }
    _layersGlowCtrl.dispose();
    _toastEntry?.remove();
    super.dispose();
  }

  // ─────────────────────────────────────────────────────────────────────────
  // GPS
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> _initLocation() async {
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.deniedForever) return;

      // handlePos et le stream sont créés EN PREMIER pour qu'un timeout du
      // getCurrentPosition initial n'empêche pas le GPS de fonctionner.
      void handlePos(double lat, double lon) {
        if (!mounted) return;
        final p = LatLng(lat, lon);
        final firstFix = !_hasGpsPosition;
        setState(() {
          _currentPosition = p;
          _hasGpsPosition = true;
          if (_recording) _trackPoints.add(p);
          if (_showHotspots) _hotspots = _computeHotspots();
        });
        if (firstFix && _followingLocation) _mapController.move(p, 13);
        else if (_followingLocation || _recording) _mapController.move(p, _mapZoom);
        if (firstFix) _fetchWind();
        if (_groupeActif && _partagePosition && _groupeId != null && _monNom != null) {
          GroupeService.publierPosition(groupeId: _groupeId!, nom: _monNom!, position: p);
        }
      }

      if (defaultTargetPlatform == TargetPlatform.iOS) {
        _positionStream = Geolocator.getPositionStream(
          locationSettings: AppleSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 3,
            activityType: ActivityType.fitness,
            pauseLocationUpdatesAutomatically: false,
            allowBackgroundLocationUpdates: true,
            showBackgroundLocationIndicator: true,
          ),
        ).listen(
          (position) {
            if (position.speed > 0.3 && position.heading >= 0 && mounted) {
              setState(() { _gpsHeading = position.heading; _gpsSpeed = position.speed; });
            }
            handlePos(position.latitude, position.longitude);
          },
          onError: (_) {},
          cancelOnError: false,
        );
      } else {
        await Permission.notification.request();
        // Android 10+ : demander "Toujours autoriser" pour éviter coupures
        // GPS sur Samsung A-series quand l'écran s'éteint
        final locStatus = await Permission.location.status;
        if (locStatus.isGranted) {
          final bgStatus = await Permission.locationAlways.status;
          if (!bgStatus.isGranted && mounted) {
            final confirmed = await showDialog<bool>(
              context: context,
              barrierDismissible: false,
              builder: (ctx) => AlertDialog(
                title: const Text('Accès à la position en arrière-plan'),
                content: const Text(
                  'OrignalScan accède à votre position GPS même lorsque '
                  "l'écran est éteint, afin de suivre votre déplacement "
                  'en forêt et enregistrer votre trace sur la carte.\n\n'
                  'Votre position reste sur votre appareil et '
                  "n'est jamais partagée sans votre consentement.",
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx, false),
                    child: const Text('Refuser'),
                  ),
                  ElevatedButton(
                    onPressed: () => Navigator.pop(ctx, true),
                    child: const Text('Autoriser'),
                  ),
                ],
              ),
            );
            if (confirmed == true) await Permission.locationAlways.request();
          }
        }
        _positionStream = Geolocator.getPositionStream(
          locationSettings: AndroidSettings(
            accuracy: LocationAccuracy.high,
            distanceFilter: 3,
            intervalDuration: const Duration(seconds: 2),
            foregroundNotificationConfig: const ForegroundNotificationConfig(
              notificationTitle: 'OrignalScan',
              notificationText: 'Suivi GPS actif',
              notificationChannelName: 'GPS OrignalScan',
              enableWakeLock: true,
            ),
          ),
        ).listen(
          (position) {
            _lastStreamUpdate = DateTime.now();
            if (position.speed > 0.3 && position.heading >= 0 && mounted) {
              setState(() { _gpsHeading = position.heading; _gpsSpeed = position.speed; });
            }
            handlePos(position.latitude, position.longitude);
          },
          onError: (_) {},
          cancelOnError: false,
        );
        _locationTimer = Timer.periodic(const Duration(seconds: 2), (_) async {
          final last = _lastStreamUpdate;
          if (last != null && DateTime.now().difference(last).inSeconds < 2) return;
          try {
            final pos = await Geolocator.getCurrentPosition(
              locationSettings: const LocationSettings(
                accuracy: LocationAccuracy.high,
                timeLimit: Duration(seconds: 25),
              ),
            );
            handlePos(pos.latitude, pos.longitude);
          } catch (_) {}
        });
      }

      // Tentative d'obtenir une position initiale rapide pour centrer la carte.
      // Si ça timeout (signal faible au chalet), ce n'est pas grave — le stream
      // ci-dessus livrera une position dès qu'un satellite sera capté.
      try {
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.medium,
            timeLimit: Duration(seconds: 60),
          ),
        );
        if (mounted && !_hasGpsPosition) {
          handlePos(pos.latitude, pos.longitude);
        }
      } catch (_) {}
    } catch (_) {}
  }

  Future<void> _goToCurrentLocation() async {
    setState(() => _loading = true);
    try {
      if (!kIsWeb) {
        final serviceEnabled = await Geolocator.isLocationServiceEnabled();
        if (!serviceEnabled) {
          if (mounted) {
            setState(() => _loading = false);
            _snackAvecReglages('Active la localisation dans les réglages');
          }
          return;
        }
      }
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.deniedForever ||
          permission == LocationPermission.denied) {
        if (mounted) {
          setState(() => _loading = false);
          _snackAvecReglages('Permission de localisation refusée');
        }
        return;
      }
      final pos = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.medium),
      ).timeout(const Duration(seconds: 15));
      if (mounted) {
        setState(() {
          _currentPosition = LatLng(pos.latitude, pos.longitude);
          _loading = false;
          _followingLocation = true;
        });
        _mapController.move(_currentPosition, 16);
        await _fetchWind();
      }
    } catch (_) {
      if (mounted) {
        setState(() => _loading = false);
        _snackAvecReglages('GPS non disponible — vérifie les réglages');
      }
    }
  }

  void _resetNorth() {
    setState(() => _headingUp = false);
    _mapController.rotate(0);
  }

  void _toggleHeadingUp() {
    if (_headingUp) {
      _resetNorth();
    } else {
      setState(() => _headingUp = true);
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Vent
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> _fetchWind() async {
    try {
      final url = Uri.parse(
        'https://api.open-meteo.com/v1/forecast'
        '?latitude=${_currentPosition.latitude}'
        '&longitude=${_currentPosition.longitude}'
        '&current=wind_speed_10m,wind_direction_10m',
      );
      final resp = await http.get(url).timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200) {
        final data = json.decode(resp.body);
        final deg = data['current']['wind_direction_10m']?.toDouble();
        final speed = data['current']['wind_speed_10m']?.toDouble();
        final prefs = await SharedPreferences.getInstance();
        await prefs.setDouble('wind_deg', deg ?? 0);
        await prefs.setDouble('wind_speed', speed ?? 0);
        await prefs.setInt('wind_ts', DateTime.now().millisecondsSinceEpoch);
        if (mounted) setState(() {
          _windDeg = deg;
          _windSpeed = speed;
          _windCached = false;
        });
      }
    } catch (_) {
      final prefs = await SharedPreferences.getInstance();
      final deg = prefs.getDouble('wind_deg');
      final speed = prefs.getDouble('wind_speed');
      if (deg != null && mounted) {
        setState(() {
          _windDeg = deg;
          _windSpeed = speed;
          _windCached = true;
        });
      }
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Territoire écoforestier
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> _reloadTerritoire() async {
    final list = await TerritoireService.listTerritoires();
    if (mounted) setState(() => _downloadedLotNoms = list.map((t) => t['id'] as String).toSet());
    if (!mounted) return;
    if (list.isEmpty) {
      geoJson = {'type': 'FeatureCollection', 'features': []};
      setState(() { _polygonsCache = []; _polygonLabels = []; _showDownloadTip = true; _territoireCheckDone = true; });
      return;
    }
    // Charger seulement la carte active (ou la première si aucune active)
    var activeId = await TerritoireService.getActiveTerritoire();
    final ids = list.map((t) => t['id'] as String).toSet();
    if (activeId == null || !ids.contains(activeId)) {
      activeId = list.first['id'] as String;
      await TerritoireService.setActiveTerritoire(activeId);
    }
    final allFeatures = <dynamic>[];
    final data = await TerritoireService.loadTerritoire(activeId);
    if (data != null) allFeatures.addAll(data['features'] as List);
    geoJson = {'type': 'FeatureCollection', 'features': allFeatures};
    final all = await compute(buildAllGeoDataIsolate, geoJson);
    if (!mounted) return;
    final polys = all['polys'] as List<Polygon>;
    final labels = (all['labels'] as List).cast<Map<String, dynamic>>();
    final rawHS = (all['hotspots'] as List).cast<Map<String, dynamic>>();
    final parsedHS = rawHS.map((e) => HotspotInfo(
      position: LatLng(e['la'] as double, e['lo'] as double),
      score: e['s'] as int,
      props: e['p'] as Map,
    )).toList();
    setState(() {
      _polygonsCache = polys;
      _polygonLabels = labels;
      _rawHotspots = parsedHS;
      if (_showHotspots) _hotspots = _computeHotspots();
      _territoireCheckDone = true;
    });

    // Charger les données hydrographiques OSM du territoire
    final water = await TerritoireService.loadWater(activeId);
    if (water != null) {
      if (mounted) setState(() => _territoireWater = water);
      // Re-fetch en arrière-plan si données vides (fetch précédent a échoué)
      final polyCount = (water['polys'] as List?)?.length ?? 0;
      final lineCount = (water['lines'] as List?)?.length ?? 0;
      if (polyCount == 0 && lineCount == 0 && _isOnline) {
        _fetchAndCacheWaterForTerritoire(activeId);
      }
    } else if (_isOnline) {
      // Pas de fichier eau (vieux territoire ou fetch échoué) → fetch en arrière-plan
      _fetchAndCacheWaterForTerritoire(activeId);
    }
  }

  void _fetchAndCacheWaterForTerritoire(String territoireId) {
    final bounds = geoJson['features'] as List;
    if (bounds.isEmpty) return;
    // Calculer le bbox à partir des features chargées
    double minLat = double.infinity, maxLat = double.negativeInfinity;
    double minLon = double.infinity, maxLon = double.negativeInfinity;
    for (final feat in bounds) {
      final geom = (feat as Map)['geometry'];
      if (geom == null) continue;
      final coords = geom['coordinates'];
      if (coords == null) continue;
      void scanRing(List ring) {
        for (final c in ring) {
          final lon = (c[0] as num).toDouble();
          final lat = (c[1] as num).toDouble();
          if (lat < minLat) minLat = lat;
          if (lat > maxLat) maxLat = lat;
          if (lon < minLon) minLon = lon;
          if (lon > maxLon) maxLon = lon;
        }
      }
      try {
        final type = geom['type'] as String?;
        if (type == 'Polygon') {
          scanRing((coords as List)[0] as List);
        } else if (type == 'MultiPolygon') {
          for (final poly in coords as List) {
            scanRing((poly as List)[0] as List);
          }
        }
      } catch (_) {}
    }
    if (minLat == double.infinity) return;
    // Limiter le bbox à ~25 km de rayon pour éviter timeout Overpass sur grands territoires
    const maxDeg = 0.22;
    final cLat = (minLat + maxLat) / 2;
    final cLon = (minLon + maxLon) / 2;
    TerritoireService.fetchAndSaveWater(
      territoireId,
      cLat - maxDeg, cLon - maxDeg,
      cLat + maxDeg, cLon + maxDeg,
    ).then((_) async {
      final w = await TerritoireService.loadWater(territoireId);
      if (w != null && mounted) setState(() => _territoireWater = w);
    });
  }

  Future<void> _loadRoads() async {
    if (_rawRoadSegs.isNotEmpty) {
      setState(() => _showRoads = true);
      _rebuildRoadPolylines();
      _fetchOsmRoads(); // rafraîchir les routes OSM sur le viewport actuel
      return;
    }
    setState(() { _roadsLoading = true; _showLayerPanel = false; });
    try {
      if (!await RoadService.isDownloaded()) {
        await RoadService.download(onStatus: (s) { if (mounted) setState(() {}); });
      }
      final segments = await RoadService.loadSegments();
      if (!mounted) return;
      final raw = segments.map((seg) {
        double minLat = 90, maxLat = -90, minLon = 180, maxLon = -180;
        final pts = seg.points.map((p) {
          if (p[0] < minLat) minLat = p[0];
          if (p[0] > maxLat) maxLat = p[0];
          if (p[1] < minLon) minLon = p[1];
          if (p[1] > maxLon) maxLon = p[1];
          return LatLng(p[0], p[1]);
        }).toList();
        return _RoadSeg(cl: seg.cl, points: pts,
            minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon);
      }).toList();
      setState(() {
        _rawRoadSegs = raw;
        _showRoads = true;
        _roadsLoading = false;
      });
      _rebuildRoadPolylines();
      _fetchOsmRoads();
    } catch (e) {
      if (mounted) {
        setState(() => _roadsLoading = false);
        _snack('Erreur chemins forestiers: $e', error: true);
      }
    }
  }

  Future<void> _fetchOsmRoads() async {
    if (!_showRoads || !mounted) return;
    try {
      final b = _mapController.camera.visibleBounds;
      // Élargir légèrement le bbox pour couvrir un peu au-delà du viewport
      final s = b.south - 0.15; final n = b.north + 0.15;
      final w = b.west - 0.15;  final e = b.east + 0.15;
      final query =
          '[out:json][timeout:30];'
          '(way["highway"~"^(secondary|tertiary|secondary_link|tertiary_link|residential|unclassified)\$"]'
          '($s,$w,$n,$e););out geom;';
      final resp = await http
          .post(Uri.parse('https://overpass-api.de/api/interpreter'), body: query)
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200 || !mounted) return;
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final elements = data['elements'] as List;
      final newSegs = <_RoadSeg>[];
      for (final el in elements) {
        if (el['type'] != 'way') continue;
        final tag = (el['tags']?['highway'] as String?) ?? '';
        final cl = (tag == 'secondary' || tag == 'secondary_link') ? 'S2' : 'S3';
        final geom = el['geometry'] as List?;
        if (geom == null || geom.length < 2) continue;
        double minLat = 90, maxLat = -90, minLon = 180, maxLon = -180;
        final pts = <LatLng>[];
        for (final node in geom) {
          final lat = (node['lat'] as num).toDouble();
          final lon = (node['lon'] as num).toDouble();
          if (lat < minLat) minLat = lat; if (lat > maxLat) maxLat = lat;
          if (lon < minLon) minLon = lon; if (lon > maxLon) maxLon = lon;
          pts.add(LatLng(lat, lon));
        }
        newSegs.add(_RoadSeg(cl: cl, points: pts,
            minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon));
      }
      if (!mounted || newSegs.isEmpty) return;
      // Accumuler (ne pas supprimer les anciens) pour garder les routes visibles en scrollant
      // Dédupliquer par premier point pour éviter les doublons stricts
      final existingKeys = _rawRoadSegs
          .where((s) => s.cl == 'S2' || s.cl == 'S3')
          .map((s) => s.points.isNotEmpty ? '${s.points.first.latitude.toStringAsFixed(5)},${s.points.first.longitude.toStringAsFixed(5)}' : '')
          .toSet();
      final deduplicated = newSegs.where((s) {
        if (s.points.isEmpty) return false;
        final key = '${s.points.first.latitude.toStringAsFixed(5)},${s.points.first.longitude.toStringAsFixed(5)}';
        return !existingKeys.contains(key);
      }).toList();
      if (deduplicated.isEmpty) return;
      _rawRoadSegs.addAll(deduplicated);
      _rebuildRoadPolylines();
    } catch (_) {}
  }

  static const _clColors = {
    '02': Color(0xFFFF3B30),
    '03': Color(0xFFFF9500),
    '04': Color(0xFFFFD60A),
    '05': Color(0xFFFFFFFF),
    'HI': Color(0xFF8E8E93),
    'S2': Color(0xFFCE93D8), // secondaire OSM
    'S3': Color(0xFF90A4AE), // tertiaire/résidentiel OSM
  };
  static const _clWidths = {
    '02': 3.5, '03': 2.5, '04': 1.8, '05': 1.2, 'HI': 1.0,
    'S2': 2.0, 'S3': 1.4,
  };

  void _rebuildRoadPolylines() {
    if (_rawRoadSegs.isEmpty || !mounted) return;
    late LatLngBounds b;
    try {
      b = _mapController.camera.visibleBounds;
    } catch (_) { return; }  // caméra pas encore initialisée
    final dLat = (b.north - b.south) * 0.25;
    final dLon = (b.east - b.west) * 0.25;
    final minLat = b.south - dLat;
    final maxLat = b.north + dLat;
    final minLon = b.west - dLon;
    final maxLon = b.east + dLon;
    final alpha = (_roadsOpacity * 255).round();

    final polylines = <Polyline>[];
    for (final seg in _rawRoadSegs) {
      if (seg.maxLat < minLat || seg.minLat > maxLat ||
          seg.maxLon < minLon || seg.minLon > maxLon) continue;
      final base = _clColors[seg.cl] ?? const Color(0xFFFFFFFF);
      polylines.add(Polyline(
        points: seg.points,
        color: base.withAlpha(alpha),
        strokeWidth: _clWidths[seg.cl] ?? 1.2,
      ));
    }
    if (mounted) setState(() => _roadPolylines = polylines);
  }

  Future<void> _fetchCadastre() async {
    if (!_showTerresPrivees) return;
    final currentZoom = _mapController.camera.zoom;
    if (currentZoom < 13.0) {
      _snack('Zoome au niveau 13+ pour voir les terres privées');
      return;
    }
    if (_cadastreLoading) return;
    setState(() => _cadastreLoading = true);
    try {
      final b = _mapController.camera.visibleBounds;
      final url = Uri.parse(
        'https://geo.environnement.gouv.qc.ca/donnees/rest/services/Reference'
        '/Cadastre_allege/MapServer/0/query'
        '?geometry=${b.southWest.longitude},${b.southWest.latitude}'
        ',${b.northEast.longitude},${b.northEast.latitude}'
        '&geometryType=esriGeometryEnvelope&inSR=4326&outSR=4326'
        '&outFields=NO_LOT&returnGeometry=true&f=geojson',
      );
      final resp = await http.get(url, headers: {
        'User-Agent': 'Mozilla/5.0',
        'Referer': 'https://geo.environnement.gouv.qc.ca',
      }).timeout(const Duration(seconds: 20));
      if (!mounted) return;
      if (resp.statusCode != 200) {
        _snack('Erreur serveur cadastre (${resp.statusCode})', error: true);
        return;
      }
      final data = json.decode(resp.body) as Map<String, dynamic>;
      final features = data['features'] as List? ?? [];
      final rings = <List<LatLng>>[];
      final noLots = <String>[];
      for (final f in features) {
        try {
          final props = f['properties'] as Map<String, dynamic>? ?? {};
          final noLot = props['NO_LOT']?.toString() ?? '';
          final geom = f['geometry'] as Map<String, dynamic>;
          final type = geom['type'] as String;
          final rawCoords = geom['coordinates'] as List;
          final outerRings = type == 'MultiPolygon'
              ? rawCoords.expand<dynamic>((r) => r as List)
              : rawCoords;
          for (final ring in outerRings) {
            final pts = (ring as List)
                .map((p) => LatLng((p[1] as num).toDouble(), (p[0] as num).toDouble()))
                .toList();
            if (pts.length >= 3) {
              rings.add(pts);
              noLots.add(noLot);
            }
          }
        } catch (e) {
          debugPrint('Cadastre ring error: $e');
        }
      }
      if (mounted && _showTerresPrivees) {
        setState(() {
          _cadastreRings = rings;
          _cadastreNoLots = noLots;
          _selectedCadastreLot = null;
        });
        if (rings.isEmpty) _snack('Aucun lot trouvé dans cette zone');
      }
    } catch (e) {
      if (mounted) _snack('Terres privées non disponibles', error: true);
      debugPrint('Cadastre error: $e');
    } finally {
      if (mounted) setState(() => _cadastreLoading = false);
    }
  }


  bool _pointInPolygon(LatLng pt, List<LatLng> poly) {
    bool inside = false;
    int j = poly.length - 1;
    for (int i = 0; i < poly.length; i++) {
      if ((poly[i].longitude > pt.longitude) != (poly[j].longitude > pt.longitude) &&
          pt.latitude <
              (poly[j].latitude - poly[i].latitude) *
                      (pt.longitude - poly[i].longitude) /
                      (poly[j].longitude - poly[i].longitude) +
                  poly[i].latitude) {
        inside = !inside;
      }
      j = i;
    }
    return inside;
  }

  void _handleMapTap(LatLng point) {
    if (_showActionPanel || _showNavPanel || _showLayerPanel) {
      setState(() {
        _showActionPanel = false;
        _showNavPanel = false;
        _showLayerPanel = false;
      });
      return;
    }
    if (_measuringMode) {
      setState(() => _measurePoints.add(point));
      return;
    }
    if (!_showTerresPrivees || _cadastreRings.isEmpty) return;
    for (int i = 0; i < _cadastreRings.length; i++) {
      if (_pointInPolygon(point, _cadastreRings[i])) {
        setState(() =>
            _selectedCadastreLot = _selectedCadastreLot == i ? null : i);
        return;
      }
    }
  }

  Future<void> _downloadLotTerritoire() async {
    final idx = _selectedCadastreLot;
    if (idx == null || idx >= _cadastreRings.length) return;
    final pts = _cadastreRings[idx];
    final noLot = idx < _cadastreNoLots.length ? _cadastreNoLots[idx] : 'inconnu';
    final lats = pts.map((p) => p.latitude);
    final lons = pts.map((p) => p.longitude);
    setState(() => _downloadingLotTerritoire = true);
    try {
      await TerritoireService.downloadTerritoire(
        nom: 'Lot $noLot',
        minLat: lats.reduce(min),
        minLon: lons.reduce(min),
        maxLat: lats.reduce(max),
        maxLon: lons.reduce(max),
      );
      await _reloadTerritoire();
      if (mounted) _snack('Carte éco — Lot $noLot téléchargée');
    } catch (e) {
      if (mounted) _snack('Erreur: $e', error: true);
    } finally {
      if (mounted) setState(() => _downloadingLotTerritoire = false);
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  int _observationBoost(LatLng pos) {
    const weights = {
      'Orignal': 5, 'Frottage': 4, 'Souille': 4,
      'Traces': 3, 'Broutage': 3, 'Crottes': 2, 'Saline': 1,
    };
    int boost = 0;
    for (final obs in _observations) {
      final obsPos = obs['pos'] as LatLng;
      final note = obs['note'] as String;
      final dist = const Distance().as(LengthUnit.Meter, pos, obsPos);
      if (dist > 500) continue;
      for (final entry in weights.entries) {
        if (note.contains(entry.key)) {
          boost += dist < 200 ? entry.value : (entry.value * 0.5).round();
          break;
        }
      }
    }
    return boost.clamp(0, 5);
  }

  // Hotspots
  // ─────────────────────────────────────────────────────────────────────────
  List<LatLng> _computeHotspots({List<List<double>> infraPoints = const []}) {
    if (_rawHotspots.isEmpty) return [];
    List<HotspotInfo> candidates = [];
    try {
      final b = _mapController.camera.visibleBounds;
      candidates = _rawHotspots
          .where((h) =>
              h.position.latitude >= b.southWest.latitude &&
              h.position.latitude <= b.northEast.latitude &&
              h.position.longitude >= b.southWest.longitude &&
              h.position.longitude <= b.northEast.longitude)
          .toList()
        ..sort((a, b) => (b.score + _observationBoost(b.position))
            .compareTo(a.score + _observationBoost(a.position)));
    } catch (_) {}

    if (candidates.isEmpty) {
      try {
        final center = _mapController.camera.center;
        final zoom = _mapController.camera.zoom;
        final delta = 360.0 / (1 << zoom.round());
        candidates = _rawHotspots
            .where((h) =>
                h.position.latitude >= center.latitude - delta &&
                h.position.latitude <= center.latitude + delta &&
                h.position.longitude >= center.longitude - delta * 1.5 &&
                h.position.longitude <= center.longitude + delta * 1.5)
            .toList()
          ..sort((a, b) => (b.score + _observationBoost(b.position))
              .compareTo(a.score + _observationBoost(a.position)));
      } catch (_) {}
    }

    final List<LatLng> result = [];
    final List<HotspotInfo> infos = [];
    for (final info in candidates) {
      final tooClose = result.any(
        (e) => const Distance().as(LengthUnit.Meter, e, info.position) < 200,
      );
      if (tooClose) continue;
      if (infraPoints.isNotEmpty) {
        final lat = info.position.latitude;
        final lon = info.position.longitude;
        final cosC = cos(lat * pi / 180);
        final nearInfra = infraPoints.any((p) =>
            sqrt(pow((p[0] - lat) * 111000, 2) +
                 pow((p[1] - lon) * 111000 * cosC, 2)) < 100);
        if (nearInfra) continue;
      }
      result.add(info.position);
      infos.add(info);
      if (result.length >= _maxResults()) break;
    }
    _hotspotInfos = infos;
    return result;
  }

  Future<void> _toggleHotspots({bool forceRefresh = false}) async {
    if (!_requirePremium()) return;
    if (_showHotspots && !forceRefresh) {
      setState(() { _showHotspots = false; _hotspots = []; });
      return;
    }
    if (!_requireEcoMap()) return;
    final center = _mapController.camera.center;
    final radiusM = _visibleRadiusM(minM: 2000);
    final infraPoints = await _fetchOsmInfra(center, radiusM);
    final spots = _computeHotspots(infraPoints: infraPoints);
    setState(() { _hotspots = spots; _showHotspots = true; });
    if (spots.isEmpty) {
      _snack('Aucune carte écoforestière téléchargée pour cette zone', error: true);
    } else {
      _snack('Zoomer l\'entièreté de votre territoire à analyser');
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Parcours
  // ─────────────────────────────────────────────────────────────────────────
  Future<void> _genererParcours({double? manualWindDeg}) async {
    final features = (geoJson['features'] as List?) ?? [];
    if (features.isEmpty) {
      _snack('Désolé, impossible de créer un parcours — Carte éco manquante', error: true);
      return;
    }
    setState(() => _loadingParcours = true);
    try {
      final startPos = _mapController.camera.center;
      final topHotspots = (_rawHotspots.toList()
            ..sort((a, b) => b.score.compareTo(a.score)))
          .take(8)
          .map((h) => [h.position.latitude, h.position.longitude])
          .toList();

      // Données hydrographiques : fichier du territoire (fiable) ou fetch live (fallback)
      Map<String, List<dynamic>> osmWater;
      if (_territoireWater['polys']!.isNotEmpty || _territoireWater['lines']!.isNotEmpty) {
        osmWater = _territoireWater;
        _osmWaterFuture = null;
      } else {
        osmWater = await (_osmWaterFuture ?? _fetchOsmWater(startPos, _distanceParcours * 1200 + 3000));
        _osmWaterFuture = null;
        if ((osmWater['polys']?.isNotEmpty ?? false) || (osmWater['lines']?.isNotEmpty ?? false)) {
          setState(() => _territoireWater = osmWater);
        } else {
          // Données eau introuvables — avertir l'utilisateur
          _snack('⚠️ Données hydrographiques non chargées — les lacs pourraient être traversés', error: true);
        }
      }
      debugPrint('OSM water: ${(osmWater['polys'] as List?)?.length ?? 0} polygones, ${(osmWater['lines'] as List?)?.length ?? 0} lignes');

      final result = await compute(buildParcoursIsolate, {
        'lat': startPos.latitude,
        'lon': startPos.longitude,
        'windRad': (manualWindDeg ?? _windDeg ?? 0) * pi / 180,
        'hasWind': manualWindDeg != null || (_isOnline && _windDeg != null),
        'hotspots': topHotspots,
        'targetDist': _distanceParcours * 1000,
        'geoJson': geoJson,
        'osmWaterPolys': osmWater['polys'],
        'osmWaterLines': osmWater['lines'],
      });

      final rawList = result['points'] as List;
      final scorePct = (result['scorePct'] as num).toDouble();
      final blockReason = (result['blockReason'] as String?) ?? '';
      final points = rawList.map((p) {
        final coords = p as List;
        return LatLng((coords[0] as num).toDouble(), (coords[1] as num).toDouble());
      }).toList();

      if (!mounted) return;
      if (blockReason == 'no_eco') {
        setState(() => _loadingParcours = false);
        _snack('Aucune carte écoforestière dans cette zone — télécharge-la d\'abord', error: true);
        return;
      }
      setState(() {
        _parcours = points;
        _showParcours = true;
        _parcoursScore = scorePct;
        _parcoursBlocked = points.length < 5;
        _loadingParcours = false;
        _activeSavedParcoursId = null;
      });
      if (points.length < 5) {
        final msg = blockReason == 'eau'
            ? 'Désolé, impossible de créer un parcours — Cours d\'eau en travers'
            : 'Désolé, impossible de créer un parcours — Terrain trop restrictif';
        _snack(msg, error: true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _loadingParcours = false);
      _snack('Désolé, impossible de créer un parcours — Erreur inattendue', error: true);
    }
  }

  Future<void> _loadSavedParcours() async {
    final uid = AuthService.uid;
    if (uid == null) return;
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('parcours')
          .orderBy('date', descending: true)
          .limit(30)
          .get();
      if (!mounted) return;
      setState(() {
        _savedParcoursList = snap.docs.map((d) => {'id': d.id, ...d.data()}).toList();
      });
    } catch (_) {}
  }

  Future<void> _saveParcours() async {
    final uid = AuthService.uid;
    if (uid == null) { _snack('Connexion requise', error: true); return; }
    if (_parcours.isEmpty) return;

    String nom = '';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final ctrl = TextEditingController();
        return AlertDialog(
          backgroundColor: const Color(0xFF1A1A1A),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Sauvegarder le parcours',
              style: TextStyle(color: Colors.white, fontSize: 16)),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            style: const TextStyle(color: Colors.white),
            decoration: const InputDecoration(
              hintText: 'Nom (optionnel)',
              hintStyle: TextStyle(color: Colors.white38),
              enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
              focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: Color(0xFFFF6B35))),
            ),
            onChanged: (v) => nom = v.trim(),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Annuler', style: TextStyle(color: Colors.white38))),
            TextButton(onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Sauvegarder', style: TextStyle(color: Color(0xFFFF6B35)))),
          ],
        );
      },
    );
    if (confirmed != true) return;

    try {
      final data = {
        'nom': nom.isEmpty ? 'Parcours du ${DateTime.now().day}/${DateTime.now().month}' : nom,
        'points': _parcours.map((p) => [p.latitude, p.longitude]).toList(),
        'score': _parcoursScore,
        'windDeg': _windDeg,
        'distanceKm': _distanceParcours,
        'date': FieldValue.serverTimestamp(),
      };
      final ref = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('parcours')
          .add(data);
      setState(() {
        _savedParcoursList.insert(0, {'id': ref.id, ...data, 'date': DateTime.now()});
        _activeSavedParcoursId = ref.id;
      });
      _snack('Parcours sauvegardé');
    } catch (_) {
      _snack('Erreur lors de la sauvegarde', error: true);
    }
  }

  Future<void> _deleteSavedParcours(String id) async {
    final uid = AuthService.uid;
    if (uid == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('parcours').doc(id).delete();
      setState(() {
        _savedParcoursList.removeWhere((p) => p['id'] == id);
        if (_activeSavedParcoursId == id) {
          _activeSavedParcoursId = null;
          _showParcours = false;
          _parcours = [];
        }
      });
    } catch (_) {}
  }

  void _loadSavedParcoursOnMap(Map<String, dynamic> saved) {
    final raw = saved['points'] as List;
    final points = raw.map((p) {
      final pair = p as List;
      return LatLng((pair[0] as num).toDouble(), (pair[1] as num).toDouble());
    }).toList();
    setState(() {
      _parcours = points;
      _parcoursScore = (saved['score'] as num?)?.toDouble() ?? 0;
      _showParcours = true;
      _parcoursBlocked = false;
      _activeSavedParcoursId = saved['id'] as String?;
      _showLayerPanel = false;
    });
    if (points.isNotEmpty) {
      _mapController.move(points.first, _mapController.camera.zoom);
    }
  }

  // Rayon visible en mètres depuis les bounds de la carte, avec un minimum garanti
  double _visibleRadiusM({double minM = 2000}) {
    try {
      final b = _mapController.camera.visibleBounds;
      final center = _mapController.camera.center;
      final latM = (b.northEast.latitude - b.southWest.latitude) / 2 * 111000;
      final lonM = (b.northEast.longitude - b.southWest.longitude) / 2 *
          111000 * cos(center.latitude * pi / 180);
      return max(sqrt(latM * latM + lonM * lonM), minM);
    } catch (_) {
      return minM;
    }
  }

  // 1 résultat max par cellule de 1000 pieds × 1000 pieds (≈305m)
  int _maxResults() => 5;

  // ─────────────────────────────────────────────────────────────────────────
  // Affût (pinch points)
  // ─────────────────────────────────────────────────────────────────────────
  Future<List<List<double>>> _fetchOsmInfra(LatLng center, double radiusM) async {
    final r = radiusM.round();
    final query =
        '[out:json][timeout:25];'
        '('
        'way["highway"~"^(motorway|trunk|primary|secondary|tertiary|unclassified|residential|service|track|path|footway|cycleway|bridleway)\$"](around:$r,${center.latitude},${center.longitude});'
        'way["building"](around:$r,${center.latitude},${center.longitude});'
        'node["building"](around:$r,${center.latitude},${center.longitude});'
        ');'
        'out geom;';
    try {
      final resp = await http
          .post(Uri.parse('https://overpass-api.de/api/interpreter'), body: query)
          .timeout(const Duration(seconds: 30));
      if (resp.statusCode != 200) return [];
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final elements = data['elements'] as List;
      final points = <List<double>>[];
      for (final el in elements) {
        if (el['type'] == 'node') {
          points.add([(el['lat'] as num).toDouble(), (el['lon'] as num).toDouble()]);
        } else if (el['type'] == 'way') {
          // Géométrie complète de la route/chemin — tous les nœuds intermédiaires
          final geom = el['geometry'] as List?;
          if (geom != null) {
            for (final node in geom) {
              final nLat = (node['lat'] as num?)?.toDouble();
              final nLon = (node['lon'] as num?)?.toDouble();
              if (nLat != null && nLon != null) points.add([nLat, nLon]);
            }
          }
        }
      }
      return points;
    } catch (_) {
      return [];
    }
  }

  static String _osmWaterCacheKey(String territoireId) => 'osm_water_$territoireId';

  Future<Map<String, List<dynamic>>> _loadOsmWaterCache() async {
    try {
      final activeId = await TerritoireService.getActiveTerritoire();
      if (activeId == null) return {'polys': [], 'lines': []};
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_osmWaterCacheKey(activeId));
      if (raw == null) return {'polys': [], 'lines': []};
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return {
        'polys': (decoded['polys'] as List?) ?? [],
        'lines': (decoded['lines'] as List?) ?? [],
      };
    } catch (_) {
      return {'polys': [], 'lines': []};
    }
  }

  Future<void> _saveOsmWaterCache(Map<String, List<dynamic>> data) async {
    try {
      final activeId = await TerritoireService.getActiveTerritoire();
      if (activeId == null) return;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_osmWaterCacheKey(activeId), jsonEncode(data));
    } catch (_) {}
  }

  Future<Map<String, List<dynamic>>> _fetchOsmWater(LatLng center, double radiusM) async {
    if (!_isOnline) return _loadOsmWaterCache();

    final pad = radiusM / 111000;
    final minLat = center.latitude - pad;
    final maxLat = center.latitude + pad;
    final minLon = center.longitude - pad / cos(center.latitude * pi / 180);
    final maxLon = center.longitude + pad / cos(center.latitude * pi / 180);
    final bbox = '${minLat.toStringAsFixed(5)},${minLon.toStringAsFixed(5)},${maxLat.toStringAsFixed(5)},${maxLon.toStringAsFixed(5)}';

    final query =
        '[out:json][timeout:35][bbox:$bbox];'
        '('
        'way["natural"="water"];'
        'relation["natural"="water"];'
        'way["waterway"="river"];'
        ');'
        'out geom;';

    Future<http.Response?> tryFetch(String url) async {
      try {
        return await http.post(Uri.parse(url), body: query)
            .timeout(const Duration(seconds: 38));
      } catch (_) { return null; }
    }

    bool hasOverpassError(Map data) =>
        (data['remark'] as String? ?? '').toLowerCase().contains('error') ||
        (data['remark'] as String? ?? '').toLowerCase().contains('timed out');

    http.Response? resp;
    for (final url in [
      'https://overpass-api.de/api/interpreter',
      'https://lz4.overpass-api.de/api/interpreter',
      'https://overpass.kumi.systems/api/interpreter',
    ]) {
      resp = await tryFetch(url);
      if (resp == null || resp.statusCode != 200) continue;
      try {
        final check = jsonDecode(resp.body) as Map<String, dynamic>;
        if (!hasOverpassError(check)) break;
      } catch (_) {}
      resp = null;
    }
    if (resp == null) return _loadOsmWaterCache();

    try {
      final data = jsonDecode(resp.body) as Map<String, dynamic>;
      final elements = data['elements'] as List;
      final polys = <List<List<double>>>[];
      final lines = <List<List<double>>>[];

      List<List<double>> parseNodes(List geom) => geom.map((n) => [
        (n['lat'] as num).toDouble(),
        (n['lon'] as num).toDouble(),
      ]).toList();

      for (final el in elements) {
        final tags = (el['tags'] as Map?) ?? {};
        final isWaterArea = tags['natural'] == 'water';
        final elType = el['type'] as String?;

        if (elType == 'relation') {
          // Assemble outer arcs into closed rings (large lakes are multipolygon relations)
          final members = el['members'] as List? ?? [];
          final outerWays = <List<List<double>>>[];
          for (final member in members) {
            if ((member['role'] as String?) != 'outer') continue;
            final geom = member['geometry'] as List?;
            if (geom == null || geom.length < 2) continue;
            outerWays.add(parseNodes(geom));
          }
          for (final ring in TerritoireService.assembleOsmRings(outerWays)) {
            polys.add(ring);
          }
        } else {
          final geom = el['geometry'] as List?;
          if (geom == null || geom.length < 2) continue;
          final nodes = parseNodes(geom);
          if (isWaterArea && nodes.length >= 3) {
            polys.add(nodes);
          } else {
            lines.add(nodes);
          }
        }
      }
      final result = {'polys': polys, 'lines': lines};
      if (polys.isNotEmpty || lines.isNotEmpty) {
        _saveOsmWaterCache(result);
        // Aussi sauvegarder dans le fichier du territoire
        final activeId = await TerritoireService.getActiveTerritoire();
        if (activeId != null) await TerritoireService.saveWater(activeId, result);
      }
      return result;
    } catch (_) {
      return _loadOsmWaterCache();
    }
  }

  Future<void> _togglePinchPoints() async {
    if (!_requirePremium()) return;
    if (_showPinchPoints) {
      setState(() { _showPinchPoints = false; _pinchPoints = []; });
      return;
    }
    if (!_requireEcoMap()) return;
    setState(() => _loadingPinch = true);
    try {
      final center = _mapController.camera.center;
      final radiusM = _visibleRadiusM(minM: 1500);
      final infraPoints = await _fetchOsmInfra(center, radiusM);
      _pinchInfraCache = infraPoints;
      final result = await compute(findPinchPointsIsolate, {
        'lat': center.latitude,
        'lon': center.longitude,
        'radiusM': radiusM,
        'geoJson': geoJson,
        'maxResults': 5,
        'infraPoints': infraPoints,
      });
      if (!mounted) return;
      setState(() {
        _pinchPoints = result.take(5).toList();
        _showPinchPoints = true;
        _loadingPinch = false;
      });
      _snack('Zoomer l\'entièreté de votre territoire à analyser');
    } catch (_) {
      if (mounted) setState(() => _loadingPinch = false);
    }
  }

  Future<void> _toggleSalines() async {
    if (!_requirePremium()) return;
    if (_showSalines) {
      setState(() { _showSalines = false; _salines = []; });
      return;
    }
    if (!_requireEcoMap()) return;
    setState(() => _loadingSalines = true);
    try {
      final center = _mapController.camera.center;
      final radiusM = _visibleRadiusM(minM: 2000);
      final b = _mapController.camera.visibleBounds;
      final infraPoints = await _fetchOsmInfra(center, radiusM);
      _salineInfraCache = infraPoints;
      final result = await compute(findSalinesIsolate, {
        'lat': center.latitude,
        'lon': center.longitude,
        'radiusM': radiusM,
        'minLat': b.south, 'maxLat': b.north,
        'minLon': b.west,  'maxLon': b.east,
        'geoJson': geoJson,
        'infraPoints': infraPoints,
        'maxResults': 5,
      });
      if (!mounted) return;
      setState(() {
        _salines = result.take(5).toList();
        _salineGen++;
        _showSalines = true;
        _loadingSalines = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loadingSalines = false);
    }
  }

  Future<void> _migrateAnciennesSouilles(List ecoFeatures) async {
    final prefs = await SharedPreferences.getInstance();
    final uid = AuthService.uid;
    if (uid == null) return;
    if (prefs.getBool('souilles_migrated_$uid') == true) return;
    final anciennes = _observations.where(
      (o) => (o['note'] as String? ?? '').contains('Souille')
    ).toList();
    if (anciennes.isEmpty) {
      await prefs.setBool('souilles_migrated_$uid', true);
      return;
    }
    int count = 0;
    for (final o in anciennes) {
      final pos = o['pos'] as LatLng?;
      if (pos == null) continue;
      final props = _ecoPropsAt(pos.latitude, pos.longitude, ecoFeatures);
      if (props == null) continue;
      final d = props['cl_drai'];
      final dInt = d is int ? d : int.tryParse(d?.toString() ?? '') ?? -1;
      final ess = (props['gr_ess'] as String? ?? '').toUpperCase();
      final typeEco = props['type_eco'] as String? ?? '';
      final eco = typeEco.length >= 2 ? typeEco.substring(0, 2).toUpperCase() : '';
      final updates = <String, dynamic>{'total': FieldValue.increment(1)};
      if (dInt >= 0) {
        updates['drain_sum'] = FieldValue.increment(dInt);
        updates['drain_count'] = FieldValue.increment(1);
      }
      if (ess.isNotEmpty) updates['ess_counts.$ess'] = FieldValue.increment(1);
      if (eco.isNotEmpty) updates['eco_counts.$eco'] = FieldValue.increment(1);
      try {
        await FirebaseFirestore.instance
            .collection('config').doc('souille_signature')
            .set(updates, SetOptions(merge: true));
        count++;
      } catch (_) {}
    }
    if (count > 0) await prefs.setBool('souilles_migrated_$uid', true);
  }

  Future<void> _contribuerSignatureGlobale(LatLng pos) async {
    try {
      final features = (geoJson['features'] as List?) ?? [];
      if (features.isEmpty) return;
      final props = _ecoPropsAt(pos.latitude, pos.longitude, features);
      if (props == null) return;
      final d = props['cl_drai'];
      final dInt = d is int ? d : int.tryParse(d?.toString() ?? '') ?? -1;
      final ess = (props['gr_ess'] as String? ?? '').toUpperCase();
      final typeEco = props['type_eco'] as String? ?? '';
      final eco = typeEco.length >= 2 ? typeEco.substring(0, 2).toUpperCase() : '';
      final updates = <String, dynamic>{'total': FieldValue.increment(1)};
      if (dInt >= 0) {
        updates['drain_sum'] = FieldValue.increment(dInt);
        updates['drain_count'] = FieldValue.increment(1);
      }
      if (ess.isNotEmpty) updates['ess_counts.$ess'] = FieldValue.increment(1);
      if (eco.isNotEmpty) updates['eco_counts.$eco'] = FieldValue.increment(1);
      await FirebaseFirestore.instance
          .collection('config').doc('souille_signature')
          .set(updates, SetOptions(merge: true));
    } catch (_) {}
  }

  Map<String, dynamic> _souilleSignature(List ecoFeatures, {Map<String, dynamic> globalSig = const {}}) {
    final confirmed = [
      ..._observations.where((o) => (o['note'] as String? ?? '').contains('Souille')),
      ..._obsGroupe.where((o) => (o['note'] as String? ?? '').contains('Souille')),
    ];
    if (confirmed.isEmpty && ecoFeatures.isEmpty && globalSig.isEmpty) return {'count': 0};
    final drains = <int>[], esss = <String>[], ecos = <String>[];
    for (final o in confirmed) {
      final pos = o['pos'] as LatLng?;
      if (pos == null) continue;
      final p = _ecoPropsAt(pos.latitude, pos.longitude, ecoFeatures);
      if (p == null) continue;
      final d = p['cl_drai'];
      final dInt = d is int ? d : int.tryParse(d?.toString() ?? '') ?? -1;
      if (dInt >= 0) drains.add(dInt);
      final e = (p['gr_ess'] as String? ?? '').toUpperCase();
      if (e.isNotEmpty) esss.add(e);
      final t = p['type_eco'] as String? ?? '';
      if (t.length >= 2) ecos.add(t.substring(0, 2).toUpperCase());
    }
    // Fusion avec la signature globale anonyme (poids 0.5x vs local)
    final globalTotal = (globalSig['total'] as num?)?.toInt() ?? 0;
    if (globalTotal > 0) {
      final gDrainCount = (globalSig['drain_count'] as num?)?.toInt() ?? 0;
      final gDrainSum = (globalSig['drain_sum'] as num?)?.toInt() ?? 0;
      if (gDrainCount > 0) {
        final gAvgDrain = gDrainSum ~/ gDrainCount;
        final virtualCount = (globalTotal / 2).round().clamp(1, 20);
        for (int i = 0; i < virtualCount; i++) drains.add(gAvgDrain);
      }
      final essCounts = (globalSig['ess_counts'] as Map?)?.cast<String, dynamic>() ?? {};
      essCounts.forEach((k, v) {
        final n = ((v as num?)?.toInt() ?? 0) ~/ 2;
        for (int i = 0; i < n.clamp(0, 10); i++) esss.add(k);
      });
      final ecoCounts = (globalSig['eco_counts'] as Map?)?.cast<String, dynamic>() ?? {};
      ecoCounts.forEach((k, v) {
        final n = ((v as num?)?.toInt() ?? 0) ~/ 2;
        for (int i = 0; i < n.clamp(0, 10); i++) ecos.add(k);
      });
    }
    if (drains.isEmpty && esss.isEmpty && ecos.isEmpty) return {'count': 0};
    String mostCommon(List<String> lst) {
      if (lst.isEmpty) return '';
      final counts = <String, int>{};
      for (final v in lst) counts[v] = (counts[v] ?? 0) + 1;
      return counts.entries.reduce((a, b) => a.value >= b.value ? a : b).key;
    }
    final avgDrain = drains.isEmpty ? -1 : (drains.reduce((a, b) => a + b) / drains.length).round();
    return {
      'count': confirmed.length + globalTotal,
      'drain': avgDrain,
      'ess': mostCommon(esss),
      'eco': mostCommon(ecos),
    };
  }

  // URLs templates WMS LiDAR (EPSG:4326, {bbox} = minLat,minLon,maxLat,maxLon)
  static const _lidarTwiUrl =
      'https://geoegl.msp.gouv.qc.ca/ws/mffpecofor.fcgi?SERVICE=WMS&VERSION=1.3.0'
      '&REQUEST=GetMap&LAYERS=lidar_twi&CRS=EPSG:4326&BBOX={bbox}'
      '&WIDTH=256&HEIGHT=256&FORMAT=image/png&STYLES=&TRANSPARENT=false';

  Future<Map<String, dynamic>?> _fetchLidarData(LatLngBounds b) async {
    if (!SatelliteCacheService.isOnline) {
      final zoom = _mapController.camera.zoom.round().clamp(10, 13);
      final twiStitch = await SatelliteCacheService.stitchWmsTiles4326(
        urlTemplate: _lidarTwiUrl,
        minLat: b.south, maxLat: b.north, minLon: b.west, maxLon: b.east,
        zoom: zoom,
      );
      if (twiStitch == null) return null;
      return {
        'twiBytes': twiStitch['bytes'],
        'width': twiStitch['width'],
        'height': twiStitch['height'],
        'minLat': twiStitch['minLat'],
        'maxLat': twiStitch['maxLat'],
        'minLon': twiStitch['minLon'],
        'maxLon': twiStitch['maxLon'],
      };
    }

    const base = 'https://geoegl.msp.gouv.qc.ca/ws/mffpecofor.fcgi?'
        'SERVICE=WMS&VERSION=1.3.0&REQUEST=GetMap'
        '&WIDTH=512&HEIGHT=512&CRS=EPSG:4326&FORMAT=image/png';
    final bbox = '${b.south},${b.west},${b.north},${b.east}';
    final twiResp = await http.get(
      Uri.parse('$base&LAYERS=lidar_twi&BBOX=$bbox&TRANSPARENT=false'),
    ).timeout(const Duration(seconds: 20));
    if (twiResp.statusCode != 200) return null;
    if (!(twiResp.headers['content-type'] ?? '').contains('image')) return null;

    final twiCodec = await ui.instantiateImageCodec(twiResp.bodyBytes);
    final twiFrame = await twiCodec.getNextFrame();
    final twiImg = twiFrame.image;
    final twiBytes = (await twiImg.toByteData(format: ui.ImageByteFormat.rawRgba))!
        .buffer.asUint8List();
    final imgW = twiImg.width;
    final imgH = twiImg.height;
    twiImg.dispose();
    return {
      'twiBytes': twiBytes,
      'width': imgW,
      'height': imgH,
      'minLat': b.south,
      'maxLat': b.north,
      'minLon': b.west,
      'maxLon': b.east,
    };
  }

  Future<void> _toggleSouilles() async {
    if (!_requirePremium()) return;
    if (_showSouilles) {
      setState(() { _showSouilles = false; _souilleSpots = []; });
      return;
    }
    if (!_requireEcoMap()) return;
    setState(() => _loadingSouilles = true);
    try {
      final b = _mapController.camera.visibleBounds;
      final lidar = await _fetchLidarData(b);
      if (lidar == null) {
        if (mounted) {
          _snack(SatelliteCacheService.isOnline
              ? 'Données LiDAR non disponibles pour cette zone'
              : 'LiDAR non disponible hors réseau — téléchargez votre territoire');
          setState(() => _loadingSouilles = false);
        }
        return;
      }

      final ecoFeatures = (geoJson['features'] as List?) ?? [];
      try {
        final gDoc = await FirebaseFirestore.instance
            .collection('config').doc('souille_signature').get();
        if (gDoc.exists) _cachedGlobalSig = gDoc.data() ?? {};
      } catch (_) {}
      if (ecoFeatures.isNotEmpty) _migrateAnciennesSouilles(ecoFeatures);
      _cachedSouilleSignature = _souilleSignature(ecoFeatures, globalSig: _cachedGlobalSig);
      final signature = _cachedSouilleSignature;
      final zoom = _mapController.camera.zoom;
      final maxResults = 5;
      final minDistFactor = zoom >= 14 ? 10 : zoom >= 12 ? 7 : 5;
      final spots = await compute(_analyzeTWIPixels, {
        'bytes': lidar['twiBytes'],
        'width': lidar['width'],
        'height': lidar['height'],
        'minLat': lidar['minLat'],
        'maxLat': lidar['maxLat'],
        'minLon': lidar['minLon'],
        'maxLon': lidar['maxLon'],
        'ecoFeatures': ecoFeatures,
        'signature': signature,
        'maxResults': maxResults,
        'minDistFactor': minDistFactor,
      });
      if (!mounted) return;
      if (spots.isEmpty) {
        _snack('Aucune souille détectée — essayez de zoomer sur une zone forestière');
        setState(() => _loadingSouilles = false);
        return;
      }
      setState(() {
        _souilleSpots = spots.map((s) => {
          'lat': s[0],
          'lon': s[1],
          'score': (s[2] * 100).round().clamp(0, 100),
        }).toList();
        _souilleGen++;
        _showSouilles = true;
        _loadingSouilles = false;
      });
    } catch (e) {
      if (mounted) {
        _snack('Erreur analyse LiDAR: $e');
        setState(() => _loadingSouilles = false);
      }
    }
  }

  Future<void> _refreshSouilles() async {
    if (!_showSouilles) return;
    if (mounted) setState(() => _refreshingSouilles = true);
    try {
      final b = _mapController.camera.visibleBounds;
      final lidar = await _fetchLidarData(b);
      if (lidar == null) return;
      final ecoFeatures = (geoJson['features'] as List?) ?? [];
      final zoom = _mapController.camera.zoom;
      const maxResults = 5;
      final minDistFactor = zoom >= 14 ? 10 : zoom >= 12 ? 7 : 5;
      final spots = await compute(_analyzeTWIPixels, {
        'bytes': lidar['twiBytes'],
        'width': lidar['width'],
        'height': lidar['height'],
        'minLat': lidar['minLat'],
        'maxLat': lidar['maxLat'],
        'minLon': lidar['minLon'],
        'maxLon': lidar['maxLon'],
        'ecoFeatures': ecoFeatures,
        'signature': _cachedSouilleSignature,
        'maxResults': maxResults,
        'minDistFactor': minDistFactor,
      });
      if (!mounted || !_showSouilles) return;
      setState(() {
        _souilleSpots = spots.map((s) => {
          'lat': s[0], 'lon': s[1],
          'score': (s[2] * 100).round().clamp(0, 100),
        }).toList();
        _souilleGen++;
        _refreshingSouilles = false;
      });
    } catch (_) {
      if (mounted) setState(() => _refreshingSouilles = false);
    }
  }

  Future<void> _refreshPinchPoints() async {
    if (!_showPinchPoints) return;
    try {
      final center = _mapController.camera.center;
      final radiusM = _visibleRadiusM(minM: 1500);
      final result = await compute(findPinchPointsIsolate, {
        'lat': center.latitude,
        'lon': center.longitude,
        'radiusM': radiusM,
        'geoJson': geoJson,
        'maxResults': 5,
        'infraPoints': _pinchInfraCache,
      });
      if (!mounted || !_showPinchPoints) return;
      setState(() => _pinchPoints = result.take(5).toList());
    } catch (_) {}
  }

  Future<void> _refreshSalines() async {
    if (!_showSalines) return;
    try {
      final center = _mapController.camera.center;
      final radiusM = _visibleRadiusM(minM: 2000);
      final b = _mapController.camera.visibleBounds;
      final result = await compute(findSalinesIsolate, {
        'lat': center.latitude,
        'lon': center.longitude,
        'radiusM': radiusM,
        'minLat': b.south, 'maxLat': b.north,
        'minLon': b.west,  'maxLon': b.east,
        'geoJson': geoJson,
        'infraPoints': _salineInfraCache,
        'maxResults': 5,
      });
      if (!mounted || !_showSalines) return;
      setState(() { _salines = result.take(5).toList(); _salineGen++; });
    } catch (_) {}
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Tracé GPS
  // ─────────────────────────────────────────────────────────────────────────
  void _toggleRecording() {
    if (_recording) {
      final pts = List<LatLng>.from(_trackPoints);
      setState(() => _recording = false);
      if (pts.length < 2) {
        _snack('Tracé trop court', error: true);
        return;
      }
      final now = DateTime.now();
      final defaultNom = 'Suivi ${now.day.toString().padLeft(2,'0')}/${now.month.toString().padLeft(2,'0')} '
          '${now.hour.toString().padLeft(2,'0')}h${now.minute.toString().padLeft(2,'0')}';
      final ctrl = TextEditingController(text: defaultNom);
      showDialog(
        context: context,
        barrierDismissible: false,
        builder: (_) => AlertDialog(
          backgroundColor: const Color(0xFF1C1C1C),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
          title: const Text('Nommer le suivi',
              style: TextStyle(color: Colors.white, fontSize: 16)),
          content: TextField(
            controller: ctrl,
            autofocus: true,
            style: const TextStyle(color: Colors.white),
            decoration: InputDecoration(
              filled: true,
              fillColor: const Color(0xFF2A2A2A),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none),
              hintText: 'Nom du suivi',
              hintStyle: const TextStyle(color: Colors.white38),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(context);
                final nom = ctrl.text.trim().isEmpty ? defaultNom : ctrl.text.trim();
                final newIdx = _savedTracks.length;
                setState(() {
                  _savedTracks.add((nom: nom, date: now, points: pts));
                  _savedTrackIds.add(null);
                });
                _saveTrack(newIdx);
                _snack('Suivi "$nom" sauvegardé');
              },
              child: const Text('Sauvegarder',
                  style: TextStyle(color: Color(0xFFFF6B35))),
            ),
          ],
        ),
      );
    } else {
      setState(() { _recording = true; _trackPoints = []; _followingLocation = true; });
      _snack('Enregistrement démarré — bouge-toi!');
    }
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Observations
  // ─────────────────────────────────────────────────────────────────────────
  // ── Cache local observations ───────────────────────────────────────────────

  String _obsCacheKey(String uid) => 'obs_cache_$uid';

  Future<void> _persistObsCache(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final list = _observations.map((o) {
      final pos = o['pos'] as LatLng;
      return {
        'id': o['id'],
        'lat': pos.latitude,
        'lon': pos.longitude,
        'note': o['note'],
        if (o['name'] != null) 'name': o['name'],
        'time': (o['time'] as DateTime).toIso8601String(),
        if (o['pending'] == true) 'pending': true,
      };
    }).toList();
    await prefs.setString(_obsCacheKey(uid), jsonEncode(list));
  }

  Future<void> _loadObsFromCache(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_obsCacheKey(uid));
    if (raw == null || !mounted) return;
    try {
      final list = (jsonDecode(raw) as List).map<Map<String, dynamic>>((m) => {
        'id': m['id'],
        'pos': LatLng((m['lat'] as num).toDouble(), (m['lon'] as num).toDouble()),
        'note': m['note'] as String,
        if (m['name'] != null) 'name': m['name'] as String,
        'time': DateTime.parse(m['time'] as String),
        if (m['pending'] == true) 'pending': true,
      }).toList();
      setState(() => _observations = list);
    } catch (_) {}
  }

  Future<void> _syncPendingObservations(String uid) async {
    final pending = _observations.where((o) => o['pending'] == true).toList();
    for (final obs in pending) {
      try {
        final pos = obs['pos'] as LatLng;
        final ref = await FirebaseFirestore.instance
            .collection('users').doc(uid).collection('observations')
            .add({
          'lat': pos.latitude, 'lon': pos.longitude,
          'note': obs['note'],
          'time': Timestamp.fromDate(obs['time'] as DateTime),
        });
        if (mounted) setState(() { obs['id'] = ref.id; obs.remove('pending'); });
      } catch (_) {}
    }
    if (pending.isNotEmpty) await _persistObsCache(uid);
  }

  Future<void> _loadPins() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('pinned_points') ?? '[]';
    try {
      final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
      if (mounted) setState(() => _pinnedPoints = list);
    } catch (_) {}
  }

  Future<void> _savePins() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pinned_points', jsonEncode(_pinnedPoints));
  }

  Future<void> _loadPdfLayers() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('pdf_layers');
    if (raw == null) return;
    final list = (jsonDecode(raw) as List).cast<Map<String, dynamic>>();
    final layers = list.map(_PdfLayerData.fromJson)
        .where((l) => File(l.imagePath).existsSync())
        .toList();
    if (mounted) setState(() => _pdfLayers = layers);
  }

  Future<void> _savePdfLayers() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pdf_layers', jsonEncode(_pdfLayers.map((l) => l.toJson()).toList()));
  }

  Future<void> _importPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
      withData: true,
    );
    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    final bytes = file.bytes;
    if (bytes == null) return;

    // Extraction GPTS depuis les octets bruts du GeoPDF (latin1 = 1 char par octet, préserve tout)
    final str = latin1.decode(bytes, allowInvalid: true);
    final m = RegExp(r'/GPTS\s*\[\s*([\d\s.\-]+)\]').firstMatch(str);
    if (m == null) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Ce PDF n\'est pas géoréférencé (aucune donnée GPTS trouvée)')));
      return;
    }
    final nums = m.group(1)!.trim().split(RegExp(r'\s+')).map(double.tryParse).whereType<double>().toList();
    if (nums.length < 8) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Coordonnées GPTS incomplètes dans ce PDF')));
      return;
    }
    // Auto-détection (lon,lat) vs (lat,lon) : au Québec lat>0 et lon<0.
    // Si le premier nombre est négatif et le deuxième positif → ordre lon,lat → on échange.
    if (nums[0] < 0 && nums[1] > 0) {
      for (int i = 0; i + 1 < nums.length; i += 2) {
        final tmp = nums[i]; nums[i] = nums[i + 1]; nums[i + 1] = tmp;
      }
    }
    // Identification géométrique des coins : on trie par lat/lon pour trouver TL/BL/BR
    // peu importe l'ordre BL→TL→TR→BR ou TL→BL→BR→TR utilisé par le PDF.
    final pts = List.generate(4, (i) => [nums[i * 2], nums[i * 2 + 1]]);
    pts.sort((a, b) => b[0].compareTo(a[0])); // lat décroissant : top 2 = nord, bottom 2 = sud
    final topPair = pts.sublist(0, 2)..sort((a, b) => a[1].compareTo(b[1]));
    final botPair = pts.sublist(2, 4)..sort((a, b) => a[1].compareTo(b[1]));
    final g1Lat = topPair[0][0], g1Lon = topPair[0][1]; // TL (nord-ouest)
    final g0Lat = botPair[0][0], g0Lon = botPair[0][1]; // BL (sud-ouest)
    final g3Lat = botPair[1][0], g3Lon = botPair[1][1]; // BR (sud-est)

    // Rendu du PDF en JPEG
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openData(bytes);
      final page = await doc.getPage(1);
      final pw = page.width;   // largeur page en points PDF
      final ph = page.height;  // hauteur page en points PDF

      // Vecteurs de direction par point PDF (depuis le coin BL du viewport)
      // Calculés à partir des coins réels GPTS pour éviter les erreurs de projection
      double dLatDx = (g3Lat - g0Lat) / 1; // sera divisé par bx2-bx1 si BBox trouvé
      double dLonDx = (g3Lon - g0Lon) / 1;
      double dLatDy = (g1Lat - g0Lat) / 1;
      double dLonDy = (g1Lon - g0Lon) / 1;
      double tlLat = g1Lat, tlLon = g1Lon;
      double blLat = g0Lat, blLon = g0Lon;
      double brLat = g3Lat, brLon = g3Lon;

      // Recherche du BBox du viewport juste avant le GPTS dans le PDF
      final searchBefore = str.substring(max(0, m.start - 800), m.start);
      final bboxMatches = RegExp(r'/BBox\s*\[\s*([\d\s.\-]+)\]').allMatches(searchBefore);
      if (bboxMatches.isNotEmpty) {
        final bNums = bboxMatches.last.group(1)!.trim()
            .split(RegExp(r'\s+')).map(double.tryParse).whereType<double>().toList();
        if (bNums.length >= 4) {
          final bx1 = bNums[0], by1 = bNums[1], bx2 = bNums[2], by2 = bNums[3];
          // Vecteurs réels par point PDF
          dLatDx = (g3Lat - g0Lat) / (bx2 - bx1);
          dLonDx = (g3Lon - g0Lon) / (bx2 - bx1);
          dLatDy = (g1Lat - g0Lat) / (by2 - by1);
          dLonDy = (g1Lon - g0Lon) / (by2 - by1);
          // Extrapolation aux coins de la page entière (marges incluses)
          blLat = g0Lat + (-bx1)*dLatDx + (-by1)*dLatDy;
          blLon = g0Lon + (-bx1)*dLonDx + (-by1)*dLonDy;
          tlLat = g1Lat + (-bx1)*dLatDx + (ph - by2)*dLatDy;
          tlLon = g1Lon + (-bx1)*dLonDx + (ph - by2)*dLonDy;
          brLat = g3Lat + (pw - bx2)*dLatDx + (-by1)*dLatDy;
          brLon = g3Lon + (pw - bx2)*dLonDx + (-by1)*dLonDy;
        }
      }

      // Plafond à 2500 px pour éviter crash OOM sur grandes cartes ZEC/passes
      const maxPx = 2500.0;
      final scale = min(maxPx / max(pw, ph), 2.0);
      final img = await page.render(
        width: pw * scale,
        height: ph * scale,
        format: PdfPageImageFormat.jpeg,
        quality: 85,
      );
      await page.close();
      if (img == null) throw Exception('rendu vide');

      final docsDir = await getApplicationDocumentsDirectory();
      final id = DateTime.now().millisecondsSinceEpoch.toString();
      final layerDir = Directory('${docsDir.path}/pdf_layers');
      await layerDir.create(recursive: true);
      final imgPath = '${layerDir.path}/$id.jpg';
      await File(imgPath).writeAsBytes(img.bytes);

      final layer = _PdfLayerData(
        id: id,
        name: file.name.replaceAll(RegExp(r'\.pdf$', caseSensitive: false), ''),
        imagePath: imgPath,
        tlLat: tlLat, tlLon: tlLon,
        blLat: blLat, blLon: blLon,
        brLat: brLat, brLon: brLon,
      );
      setState(() => _pdfLayers.add(layer));
      _savePdfLayers();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Erreur lors du traitement du PDF: $e')));
    } finally {
      await doc?.close();
    }
  }

  bool _isPinned(LatLng pos) => _pinnedPoints.any((p) =>
      (p['lat'] as double).toStringAsFixed(5) == pos.latitude.toStringAsFixed(5) &&
      (p['lon'] as double).toStringAsFixed(5) == pos.longitude.toStringAsFixed(5));

  void _togglePin(String type, LatLng pos) {
    final pinned = _isPinned(pos);
    setState(() {
      if (pinned) {
        _pinnedPoints.removeWhere((p) =>
            (p['lat'] as double).toStringAsFixed(5) == pos.latitude.toStringAsFixed(5) &&
            (p['lon'] as double).toStringAsFixed(5) == pos.longitude.toStringAsFixed(5));
      } else {
        _pinnedPoints.add({'type': type, 'lat': pos.latitude, 'lon': pos.longitude});
      }
    });
    _savePins();
    if (_groupeActif && _groupeId != null && _monNom != null) {
      if (pinned) {
        GroupeService.supprimerEpingle(
            groupeId: _groupeId!, nom: _monNom!,
            lat: pos.latitude, lon: pos.longitude);
      } else {
        GroupeService.publierEpingle(
            groupeId: _groupeId!, nom: _monNom!,
            type: type, lat: pos.latitude, lon: pos.longitude);
      }
    }
  }

  LatLng? _parseCoords(String input) {
    input = input.trim();
    // Format décimal: "47.5000, -74.0000" ou "46.8123 -71.2456"
    final dec = RegExp(r'^(-?\d+\.?\d*)[,\s]+(-?\d+\.?\d*)$');
    final dm = dec.firstMatch(input);
    if (dm != null) {
      final lat = double.tryParse(dm.group(1)!);
      final lon = double.tryParse(dm.group(2)!);
      if (lat != null && lon != null && lat.abs() <= 90 && lon.abs() <= 180) {
        return LatLng(lat, lon);
      }
    }
    // Format DMS: 46°48'44"N 71°14'44"W
    final dms = RegExp(
      "(\\d+)\\s*°\\s*(\\d+)\\s*[']\\s*(\\d+(?:\\.\\d+)?)\\s*[\"]?\\s*([NS])[,\\s]+(\\d+)\\s*°\\s*(\\d+)\\s*[']\\s*(\\d+(?:\\.\\d+)?)\\s*[\"]?\\s*([EW])",
      caseSensitive: false,
    );
    final mm = dms.firstMatch(input);
    if (mm != null) {
      double toDec(String d, String m, String s) =>
          double.parse(d) + double.parse(m) / 60 + double.parse(s) / 3600;
      double lat = toDec(mm.group(1)!, mm.group(2)!, mm.group(3)!);
      double lon = toDec(mm.group(5)!, mm.group(6)!, mm.group(7)!);
      if (mm.group(4)!.toUpperCase() == 'S') lat = -lat;
      if (mm.group(8)!.toUpperCase() == 'W') lon = -lon;
      return LatLng(lat, lon);
    }
    return null;
  }

  void _showCoordsSearch() {
    final ctrl = TextEditingController();
    String? erreur;
    bool searching = false;
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          backgroundColor: const Color(0xFF2D2D2D),
          title: const Text('Rechercher un lieu',
              style: TextStyle(color: Colors.white, fontSize: 15)),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctrl,
                autofocus: true,
                style: const TextStyle(color: Colors.white),
                decoration: InputDecoration(
                  hintText: 'Ville, lac, coordonnées…',
                  hintStyle: const TextStyle(color: Colors.white38),
                  errorText: erreur,
                  prefixIcon: searching
                      ? const Padding(
                          padding: EdgeInsets.all(12),
                          child: SizedBox(width: 16, height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFFF6B35))))
                      : const Icon(Icons.search_rounded, color: Colors.white38, size: 20),
                  enabledBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: Colors.white24)),
                  focusedBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: Color(0xFFFF6B35))),
                  errorBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: Colors.redAccent)),
                  focusedErrorBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: Colors.redAccent)),
                ),
                onSubmitted: (_) => _submitRecherche(ctrl.text, ctx, setS,
                    (e) => erreur = e, (v) => searching = v),
              ),
              const SizedBox(height: 8),
              const Text(
                'Exemples : Senneterre · Lac Pikauba\n47.5000, -74.0000 · 47°30\'00"N 74°00\'00"W',
                style: TextStyle(color: Colors.white38, fontSize: 11),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Annuler', style: TextStyle(color: Colors.white38)),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFFFF6B35), foregroundColor: Colors.white),
              onPressed: searching ? null : () => _submitRecherche(ctrl.text, ctx, setS,
                  (e) => erreur = e, (v) => searching = v),
              child: const Text('Aller'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _submitRecherche(String text, BuildContext ctx, StateSetter setS,
      void Function(String?) setErr, void Function(bool) setSearching) async {
    text = text.trim();
    if (text.isEmpty) return;

    // Essai coordonnées d'abord
    final coords = _parseCoords(text);
    if (coords != null) {
      Navigator.pop(ctx);
      _mapController.move(coords, _mapZoom < 14 ? 15 : _mapZoom);
      setState(() => _coordPreview = coords);
      Future.delayed(const Duration(milliseconds: 300), () {
        if (mounted) _showCoordPreviewDialog(coords);
      });
      return;
    }

    // Géocodage Nominatim
    setS(() { setErr(null); setSearching(true); });
    try {
      final uri = Uri.parse('https://nominatim.openstreetmap.org/search')
          .replace(queryParameters: {
        'q': text,
        'format': 'json',
        'limit': '5',
        'accept-language': 'fr',
        'countrycodes': 'ca',
      });
      final resp = await http.get(uri,
          headers: {'User-Agent': 'OrignalScan/1.0 bastienbouchard@gmail.com'});
      if (!ctx.mounted) return;
      setS(() => setSearching(false));

      if (resp.statusCode != 200) {
        setS(() => setErr('Erreur réseau (${resp.statusCode})'));
        return;
      }
      final List results = json.decode(resp.body) as List;
      if (results.isEmpty) {
        setS(() => setErr('Aucun résultat trouvé'));
        return;
      }
      if (results.length == 1) {
        final pos = LatLng(
          double.parse(results[0]['lat'] as String),
          double.parse(results[0]['lon'] as String),
        );
        Navigator.pop(ctx);
        _mapController.move(pos, 13);
        setState(() => _coordPreview = pos);
        Future.delayed(const Duration(milliseconds: 300), () {
          if (mounted) _showCoordPreviewDialog(pos);
        });
        return;
      }
      // Plusieurs résultats → picker
      if (!ctx.mounted) return;
      Navigator.pop(ctx);
      _showGeocodingPicker(results);
    } catch (_) {
      if (ctx.mounted) setS(() { setSearching(false); setErr('Erreur réseau'); });
    }
  }

  void _showGeocodingPicker(List results) {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF2D2D2D),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const SizedBox(height: 12),
          Container(width: 36, height: 4,
              decoration: BoxDecoration(color: Colors.white24, borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 12),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 16),
            child: Text('Choisir un résultat',
                style: TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.bold)),
          ),
          const SizedBox(height: 8),
          ...results.take(5).map((r) {
            final pos = LatLng(
              double.parse(r['lat'] as String),
              double.parse(r['lon'] as String),
            );
            final nom = r['display_name'] as String? ?? '';
            final parts = nom.split(', ');
            final titre = parts.first;
            final sous = parts.skip(1).take(2).join(', ');
            return ListTile(
              leading: const Icon(Icons.place_rounded, color: Color(0xFFFF6B35), size: 20),
              title: Text(titre, style: const TextStyle(color: Colors.white, fontSize: 13)),
              subtitle: sous.isNotEmpty
                  ? Text(sous, style: const TextStyle(color: Colors.white38, fontSize: 11))
                  : null,
              onTap: () {
                Navigator.pop(context);
                _mapController.move(pos, 13);
                setState(() => _coordPreview = pos);
                Future.delayed(const Duration(milliseconds: 300), () {
                  if (mounted) _showCoordPreviewDialog(pos);
                });
              },
            );
          }),
          const SizedBox(height: 8),
        ]),
      ),
    );
  }

  void _submitCoords(String text, BuildContext ctx, StateSetter setS, void Function(String?) setErr) {
    final pos = _parseCoords(text);
    if (pos == null) {
      setS(() => setErr('Format invalide'));
      return;
    }
    Navigator.pop(ctx);
    _mapController.move(pos, _mapZoom < 14 ? 15 : _mapZoom);
    setState(() => _coordPreview = pos);
    // Afficher dialog de sauvegarde après déplacement
    Future.delayed(const Duration(milliseconds: 300), () {
      if (!mounted) return;
      _showCoordPreviewDialog(pos);
    });
  }

  void _showCoordPreviewDialog(LatLng pos) {
    final nomCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF2D2D2D),
        title: Row(children: [
          Expanded(child: _coordsWidget(pos)),
          IconButton(
            icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
            onPressed: () { Navigator.pop(ctx); setState(() => _coordPreview = null); },
            padding: EdgeInsets.zero, constraints: const BoxConstraints(),
          ),
        ]),
        content: TextField(
          controller: nomCtrl,
          style: const TextStyle(color: Colors.white),
          decoration: const InputDecoration(
            hintText: 'Nom du favori (optionnel)',
            hintStyle: TextStyle(color: Colors.white38),
            enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
            focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFFF6B35))),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () { Navigator.pop(ctx); setState(() => _coordPreview = null); },
            child: const Text('Fermer', style: TextStyle(color: Colors.white38)),
          ),
          ElevatedButton.icon(
            style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFFF6B35), foregroundColor: Colors.white),
            icon: const Icon(Icons.star_rounded, size: 16),
            label: const Text('Sauvegarder'),
            onPressed: () {
              Navigator.pop(ctx);
              setState(() {
                _coordPreview = null;
                final nom = nomCtrl.text.trim();
                _pinnedPoints.add({
                  'type': 'coordonnees',
                  'lat': pos.latitude,
                  'lon': pos.longitude,
                  if (nom.isNotEmpty) 'nom': nom,
                });
              });
              _savePins();
              if (_groupeActif && _groupeId != null && _monNom != null) {
                GroupeService.publierEpingle(
                    groupeId: _groupeId!, nom: _monNom!,
                    type: 'coordonnees', lat: pos.latitude, lon: pos.longitude);
              }
            },
          ),
        ],
      ),
    );
  }

  Future<void> _loadObservations() async {
    final uid = AuthService.uid;
    if (uid == null) return;
    // Charge le cache local immédiatement (fonctionne hors ligne)
    await _loadObsFromCache(uid);
    // Sync Firestore si en ligne
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('observations')
          .orderBy('time', descending: false)
          .get();
      if (!mounted) return;
      final remote = snap.docs.map<Map<String, dynamic>>((doc) {
        final d = doc.data();
        return {
          'id': doc.id,
          'pos': LatLng((d['lat'] as num).toDouble(), (d['lon'] as num).toDouble()),
          'note': d['note'] as String,
          if (d['name'] != null) 'name': d['name'] as String,
          'time': (d['time'] as Timestamp).toDate(),
        };
      }).toList();
      // Fusionne : garde les pending locaux non encore synchros
      final pendingLocal = _observations.where((o) => o['pending'] == true).toList();
      setState(() => _observations = [...remote, ...pendingLocal]);
      await _persistObsCache(uid);
    } catch (_) {}
  }

  Future<void> _saveObservation(Map<String, dynamic> obs) async {
    final uid = AuthService.uid;
    if (uid == null) return;
    // Sauvegarde locale immédiate
    await _persistObsCache(uid);
    // Sync Firestore
    try {
      final pos = obs['pos'] as LatLng;
      final ref = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('observations')
          .add({
        'lat': pos.latitude, 'lon': pos.longitude,
        'note': obs['note'],
        if (obs['name'] != null) 'name': obs['name'],
        'time': Timestamp.fromDate(obs['time'] as DateTime),
      });
      if (mounted) setState(() { obs['id'] = ref.id; obs.remove('pending'); });
      await _persistObsCache(uid);
      if ((obs['note'] as String? ?? '').contains('Souille')) _contribuerSignatureGlobale(pos);
    } catch (_) {
      // Hors ligne — marque comme pending pour sync ultérieure
      if (mounted) setState(() => obs['pending'] = true);
      await _persistObsCache(uid);
    }
  }

  Future<void> _deleteObservation(int idx) async {
    final obs = _observations[idx];
    final id = obs['id'] as String?;
    final pos = obs['pos'] as LatLng;
    setState(() => _observations.removeAt(idx));
    final uid = AuthService.uid;
    if (uid != null) await _persistObsCache(uid);
    // Supprime la copie personnelle
    if (id != null && obs['pending'] != true) {
      try {
        await FirebaseFirestore.instance
            .collection('users').doc(uid!).collection('observations')
            .doc(id).delete();
      } catch (_) {}
    }
    // Supprime aussi la copie dans le groupe si elle est partagée
    if (_obsPartagees && _groupeId != null && _monNom != null) {
      try {
        final note = obs['note'] as String? ?? '';
        final snap = await FirebaseFirestore.instance
            .collection('groupes').doc(_groupeId!).collection('observations')
            .where('nom', isEqualTo: _monNom)
            .where('lat', isEqualTo: pos.latitude)
            .where('lon', isEqualTo: pos.longitude)
            .where('note', isEqualTo: note)
            .get();
        for (final doc in snap.docs) { await doc.reference.delete(); }
      } catch (_) {}
    }
  }

  // ── Cache local tracés ────────────────────────────────────────────────────

  String _trackCacheKey(String uid) => 'tracks_cache_$uid';

  Future<void> _persistTrackCache(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final list = List.generate(_savedTracks.length, (i) => {
      'id': _savedTrackIds.length > i ? _savedTrackIds[i] : null,
      'nom': _savedTracks[i].nom,
      'date': _savedTracks[i].date.toIso8601String(),
      'points': _savedTracks[i].points
          .map((p) => {'lat': p.latitude, 'lon': p.longitude}).toList(),
    });
    await prefs.setString(_trackCacheKey(uid), jsonEncode(list));
  }

  Future<void> _loadTracksFromCache(String uid) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_trackCacheKey(uid));
    if (raw == null || !mounted) return;
    try {
      final list = jsonDecode(raw) as List;
      setState(() {
        for (final m in list) {
          _savedTracks.add((
            nom: (m['nom'] as String?) ?? '',
            date: DateTime.parse(m['date'] as String),
            points: (m['points'] as List).map((p) =>
                LatLng((p['lat'] as num).toDouble(), (p['lon'] as num).toDouble())).toList(),
          ));
          _savedTrackIds.add(m['id'] as String?);
        }
      });
    } catch (_) {}
  }

  Future<void> _loadTracks() async {
    final uid = AuthService.uid;
    if (uid == null) return;
    await _loadTracksFromCache(uid);
    try {
      final snap = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('tracks')
          .orderBy('date', descending: false)
          .get();
      if (!mounted) return;
      final tracks = <({String nom, DateTime date, List<LatLng> points})>[];
      final ids = <String?>[];
      for (final doc in snap.docs) {
        final d = doc.data();
        tracks.add((
          nom: (d['nom'] as String?) ?? '',
          date: (d['date'] as Timestamp).toDate(),
          points: (d['points'] as List).map((p) =>
              LatLng((p['lat'] as num).toDouble(), (p['lon'] as num).toDouble())).toList(),
        ));
        ids.add(doc.id);
      }
      if (tracks.isNotEmpty) {
        setState(() {
          _savedTracks.clear();
          _savedTrackIds.clear();
          _savedTracks.addAll(tracks);
          _savedTrackIds.addAll(ids);
        });
        await _persistTrackCache(uid);
      }
    } catch (_) {}
  }

  Future<void> _saveTrack(int idx) async {
    final uid = AuthService.uid;
    if (uid == null) return;
    await _persistTrackCache(uid);
    try {
      final track = _savedTracks[idx];
      final ref = await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('tracks')
          .add({
        'nom': track.nom,
        'date': Timestamp.fromDate(track.date),
        'points': track.points
            .map((p) => <String, dynamic>{'lat': p.latitude, 'lon': p.longitude})
            .toList(),
      });
      if (mounted) setState(() => _savedTrackIds[idx] = ref.id);
      await _persistTrackCache(uid);
    } catch (_) {}
  }

  Future<void> _renameTrack(int idx, String newNom) async {
    final old = _savedTracks[idx];
    setState(() => _savedTracks[idx] = (nom: newNom, date: old.date, points: old.points));
    final uid = AuthService.uid;
    if (uid == null) return;
    await _persistTrackCache(uid);
    final id = idx < _savedTrackIds.length ? _savedTrackIds[idx] : null;
    if (id == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('users').doc(uid).collection('tracks')
          .doc(id).update({'nom': newNom});
    } catch (_) {}
  }

  Future<void> _deleteTrack(int idx) async {
    final id = idx < _savedTrackIds.length ? _savedTrackIds[idx] : null;
    setState(() {
      _savedTracks.removeAt(idx);
      if (idx < _savedTrackIds.length) _savedTrackIds.removeAt(idx);
    });
    final uid = AuthService.uid;
    if (uid != null) await _persistTrackCache(uid);
    if (id == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('users').doc(uid!).collection('tracks')
          .doc(id).delete();
    } catch (_) {}
  }

  void _centerOnTrack(int idx) {
    if (idx >= _savedTracks.length) return;
    final pts = _savedTracks[idx].points;
    if (pts.isEmpty) return;
    final lats = pts.map((p) => p.latitude);
    final lngs = pts.map((p) => p.longitude);
    final centerLat = (lats.reduce(min) + lats.reduce(max)) / 2;
    final centerLng = (lngs.reduce(min) + lngs.reduce(max)) / 2;
    _mapController.move(LatLng(centerLat, centerLng), 14);
    setState(() => _followingLocation = false);
  }

  void _addObservation() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => Padding(
        padding: EdgeInsets.fromLTRB(0, 12, 0, MediaQuery.of(ctx).viewPadding.bottom),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Center(child: Container(width: 32, height: 3,
                decoration: BoxDecoration(color: Colors.white24,
                    borderRadius: BorderRadius.circular(2)))),
            const SizedBox(height: 14),
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 20),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text('Type d\'observation',
                    style: TextStyle(color: Colors.white,
                        fontSize: 15, fontWeight: FontWeight.bold)),
              ),
            ),
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.55),
              child: ListView.separated(
                shrinkWrap: true,
                itemCount: _typesObservation.length,
                separatorBuilder: (_, __) => const Divider(height: 1, color: Colors.white10, indent: 64),
                itemBuilder: (_, i) {
                  final t = _typesObservation[i];
                  return InkWell(
                    onTap: () {
                      final pos = _mapController.camera.center;
                      Navigator.pop(context);
                      final nameCtrl = TextEditingController();
                      showDialog(
                        context: context,
                        barrierColor: Colors.black54,
                        builder: (dCtx) => AlertDialog(
                          backgroundColor: const Color(0xFF1C1C1C),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                          title: Row(children: [
                            obsIcon('${t.$1} ${t.$2}', size: 24),
                            const SizedBox(width: 10),
                            Text(t.$2, style: const TextStyle(color: Colors.white, fontSize: 16)),
                          ]),
                          content: TextField(
                            controller: nameCtrl,
                            autofocus: true,
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              hintText: 'Nom (optionnel)',
                              hintStyle: TextStyle(color: Colors.white38),
                              enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white24)),
                              focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: Color(0xFFFF6B35))),
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dCtx),
                              child: const Text('Annuler', style: TextStyle(color: Colors.white38)),
                            ),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFFF6B35)),
                              onPressed: () {
                                Navigator.pop(dCtx);
                                final name = nameCtrl.text.trim();
                                final obs = <String, dynamic>{
                                  'pos': pos,
                                  'note': '${t.$1} ${t.$2}',
                                  if (name.isNotEmpty) 'name': name,
                                  'time': DateTime.now(),
                                };
                                final newIdx = _observations.length;
                                setState(() {
                                  _observations.add(obs);
                                  _newObsIdx = newIdx;
                                });
                                _saveObservation(obs);
                                _snack('${t.$2} ajouté');
                                Future.delayed(const Duration(milliseconds: 800),
                                    () { if (mounted) setState(() => _newObsIdx = null); });
                              },
                              child: const Text('Ajouter', style: TextStyle(color: Colors.black)),
                            ),
                          ],
                        ),
                      );
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                      child: Row(children: [
                        SizedBox(width: 36, height: 36, child: obsIcon('${t.$1} ${t.$2}', size: 36)),
                        const SizedBox(width: 16),
                        Text(t.$2, style: const TextStyle(color: Colors.white, fontSize: 15)),
                      ]),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Groupe
  // ─────────────────────────────────────────────────────────────────────────
  void _sharePosition() {
    if (!_requirePremium()) return;
    _groupeActif ? _panelGroupe() : _dialogueRejoindre();
  }

  String _genererCode() {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    final rand = Random();
    return List.generate(6, (_) => chars[rand.nextInt(chars.length)]).join();
  }

  void _dialogueRejoindre() {
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF2D2D2D),
        title: const Text('Groupe de chasseurs',
            style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text('Tu veux créer un nouveau groupe ou rejoindre un groupe existant ?',
              style: TextStyle(color: Colors.white60, fontSize: 13)),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Annuler', style: TextStyle(color: Colors.white38))),
          TextButton(
              onPressed: () { Navigator.pop(context); _dialogueCreer(); },
              child: const Text('Créer', style: TextStyle(color: Color(0xFF4A90E2)))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2D5016)),
            onPressed: () { Navigator.pop(context); _dialogueCode(); },
            child: const Text('Rejoindre', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _dialogueCreer() {
    final nomCtrl = TextEditingController(text: _monNom);
    final groupeNomCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF2D2D2D),
        title: const Text('Créer un groupe', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          _inputField(nomCtrl, 'Ton nom'),
          const SizedBox(height: 12),
          _inputField(groupeNomCtrl, 'Nom du groupe (ex: Chasse Laurentides)'),
          const SizedBox(height: 8),
          const Text('Un code unique sera généré à partager avec tes coéquipiers.',
              style: TextStyle(color: Colors.white38, fontSize: 11)),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Annuler', style: TextStyle(color: Colors.white38))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2D5016)),
            onPressed: () {
              final nom = nomCtrl.text.trim();
              final nomGroupe = groupeNomCtrl.text.trim();
              if (nom.isEmpty || nomGroupe.isEmpty) return;
              final code = _genererCode();
              Navigator.pop(context);
              _rejoindreGroupe(nom, code, nomGroupe);
              GroupeService.creerGroupe(code, nomGroupe);
              _dialogueCodeGenere(code, nomGroupe);
            },
            child: const Text('Créer', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _dialogueCodeGenere(String code, String nomGroupe) {
    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF2D2D2D),
        title: const Text('Groupe créé !', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('Partage ce code avec tes coéquipiers pour qu\'ils rejoignent "$nomGroupe" :',
              style: const TextStyle(color: Colors.white60, fontSize: 13)),
          const SizedBox(height: 16),
          GestureDetector(
            onTap: () {
              _snack('Code copié !');
            },
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFFF6B35).withOpacity(0.6)),
              ),
              child: Column(children: [
                Text(code,
                    style: const TextStyle(color: Color(0xFFFF6B35), fontSize: 32,
                        fontWeight: FontWeight.w900, letterSpacing: 6)),
                const SizedBox(height: 4),
                const Text('Appuie pour copier', style: TextStyle(color: Colors.white38, fontSize: 10)),
              ]),
            ),
          ),
        ]),
        actions: [
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2D5016)),
            onPressed: () => Navigator.pop(context),
            child: const Text('OK', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _dialogueCode() {
    final nomCtrl = TextEditingController(text: _monNom);
    final codeCtrl = TextEditingController(text: _groupeId);
    showDialog(
      context: context,
      builder: (_) => AlertDialog(
        backgroundColor: const Color(0xFF2D2D2D),
        title: const Text('Rejoindre un groupe', style: TextStyle(color: Colors.white, fontSize: 16)),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          _inputField(nomCtrl, 'Ton nom'),
          const SizedBox(height: 12),
          _inputField(codeCtrl, 'Code du groupe (6 caractères)'),
          const SizedBox(height: 8),
          const Text('Entre le code reçu de ton chef de groupe.',
              style: TextStyle(color: Colors.white38, fontSize: 11)),
        ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('Annuler', style: TextStyle(color: Colors.white38))),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2D5016)),
            onPressed: () async {
              final nom = nomCtrl.text.trim();
              final code = codeCtrl.text.trim().toUpperCase();
              if (nom.isEmpty || code.isEmpty) return;
              Navigator.pop(context);
              final nomGroupe = await GroupeService.getNomGroupe(code);
              _rejoindreGroupe(nom, code, nomGroupe ?? code);
            },
            child: const Text('Rejoindre', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
    );
  }

  void _panelGroupe() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF2D2D2D),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.55,
        minChildSize: 0.35,
        maxChildSize: 0.92,
        expand: false,
        builder: (_, scrollCtrl) => SingleChildScrollView(
          controller: scrollCtrl,
          child: Padding(
            padding: EdgeInsets.fromLTRB(20, 16, 20, 32 + MediaQuery.of(ctx).viewPadding.bottom),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 36, height: 4, margin: const EdgeInsets.only(bottom: 16),
                  decoration: BoxDecoration(
                      color: Colors.white24, borderRadius: BorderRadius.circular(2)),
                ),
            Row(children: [
              const Icon(Icons.people, color: Color(0xFF4A90E2), size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_groupeNom ?? _groupeId ?? 'Groupe actif',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 15,
                              fontWeight: FontWeight.bold)),
                      Text('Code : ${_groupeId ?? ''}',
                          style: const TextStyle(
                              color: Color(0xFF4A90E2), fontSize: 12)),
                    ]),
              ),
              TextButton(
                onPressed: () { Navigator.pop(context); _quitterGroupe(); },
                child: const Text('Quitter',
                    style: TextStyle(color: Color(0xFFFF6B35), fontSize: 13)),
              ),
              IconButton(
                icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                onPressed: () => Navigator.pop(context),
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(),
              ),
            ]),
            const Divider(color: Colors.white12, height: 24),
            _groupeTile(Icons.chat_bubble_rounded, 'Clavardage du groupe',
                'Messages entre chasseurs', () {
              Navigator.pop(context);
              _markChatSeen(_groupeId!);
              Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => ChatPage(
                        groupeId: _groupeId!, monNom: _monNom!),
                  ));
            }, badge: _unreadMessages),
            _groupeTile(
                _partagePosition ? Icons.location_off_rounded : Icons.location_on_rounded,
                _partagePosition ? 'Arrêter le partage GPS' : 'Partager ma position',
                _partagePosition ? 'Ta position est visible par le groupe' : 'Partager ton GPS avec le groupe',
                () {
              Navigator.pop(context);
              setState(() => _partagePosition = !_partagePosition);
              if (_partagePosition) {
                GroupeService.publierPosition(
                    groupeId: _groupeId!, nom: _monNom!, position: _currentPosition);
                _snack('Position GPS partagée avec le groupe');
              } else {
                GroupeService.quitter(_groupeId!, _monNom!);
                _snack('Partage de position arrêté', error: true);
              }
            }),
            _groupeTile(
                _obsPartagees ? Icons.pin_drop_outlined : Icons.pin_drop_rounded,
                _obsPartagees ? 'Arrêter le partage obs.' : 'Partager mes observations',
                _obsPartagees ? 'Tes observations sont visibles' : 'Frottages, souilles, traces…',
                () { Navigator.pop(context); _partagerObservations(); }),
            _groupeTile(
                _tracesPartages ? Icons.route_outlined : Icons.route_rounded,
                _tracesPartages ? 'Arrêter le partage tracés' : 'Partager mes tracés',
                _tracesPartages ? 'Tes tracés sont visibles' : 'Tracés GPS du groupe',
                () { Navigator.pop(context); _partagerTraces(); }),
            _groupeTile(
                Icons.swap_horiz_rounded,
                'Changer de groupe',
                'Quitter ce groupe et en rejoindre un autre',
                () {
              Navigator.pop(context);
              _quitterGroupe();
              _dialogueRejoindre();
            }),
            _groupeTile(
              Icons.people_alt_rounded,
              'Visibilité des membres',
              _chasseursMasques.isEmpty
                  ? 'Masquer temporairement un partenaire'
                  : '${_chasseursMasques.length} membre(s) masqué(s)',
              () { Navigator.pop(context); _ouvrirMenuMembres(); },
              badge: _chasseursMasques.length,
            ),
          ],
        ),
      ),
    ),
  ),
);
  }

  Future<void> _loadGroupePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final code = prefs.getString('last_groupe_code');
    final nom = prefs.getString('last_groupe_nom');
    final nomGroupe = prefs.getString('last_groupe_nomgroupe');
    if (code != null && nom != null && mounted) {
      _rejoindreGroupe(nom, code, nomGroupe);
    }
  }

  void _rejoindreGroupe(String nom, String groupeId, [String? nomGroupe]) {
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('last_groupe_code', groupeId);
      prefs.setString('last_groupe_nom', nom);
      if (nomGroupe != null) prefs.setString('last_groupe_nomgroupe', nomGroupe);
    });
    setState(() {
      _monNom = nom;
      _groupeId = groupeId;
      _groupeNom = nomGroupe ?? groupeId;
      _groupeActif = true;
      _partagePosition = false;
    });
    _groupeStream?.cancel();
    _groupeStream = GroupeService.ecouterGroupe(groupeId, nom).listen(
      (membres) { if (mounted) setState(() => _membres = membres); },
      onError: (_) {}, cancelOnError: false,
    );
    _obsGroupeSub?.cancel();
    _obsGroupeSub = GroupeService.ecouterObservations(groupeId, nom).listen(
      (obs) { if (mounted) setState(() => _obsGroupe = obs); },
      onError: (_) {}, cancelOnError: false,
    );
    _tracesGroupeSub?.cancel();
    _tracesGroupeSub = GroupeService.ecouterTraces(groupeId, nom).listen(
      (traces) { if (mounted) setState(() => _tracesGroupe = traces); },
      onError: (_) {}, cancelOnError: false,
    );
    _groupePinsSub?.cancel();
    _groupePinsSub = GroupeService.ecouterEpingles(groupeId, nom).listen(
      (pins) { if (mounted) setState(() => _groupePins = pins); },
      onError: (_) {}, cancelOnError: false,
    );
    _loadLastSeenTs(groupeId);
    _startChatStream(groupeId);
    _snack('Groupe "$groupeId" rejoint');
  }

  void _startChatStream(String groupeId) {
    _chatSub?.cancel();
    _chatInitialized = false;
    _chatSub = FirebaseFirestore.instance
        .collection('groupes')
        .doc(groupeId)
        .collection('messages')
        .orderBy('ts', descending: false)
        .limitToLast(50)
        .snapshots()
        .listen((snap) {
      if (!mounted) return;
      int count = 0;
      Map<String, dynamic>? latestNew;
      for (final doc in snap.docs) {
        final ts = doc['ts'] as Timestamp?;
        final nom = doc['nom'] as String?;
        if (ts == null || nom == _monNom) continue;
        final seen = _lastSeenMsgTs;
        if (seen == null || ts.millisecondsSinceEpoch > seen.millisecondsSinceEpoch) {
          count++;
          latestNew = doc.data() as Map<String, dynamic>;
        }
      }
      if (_chatInitialized && count > _unreadMessages && latestNew != null) {
        _showChatBanner(
          latestNew['nom'] as String? ?? '',
          latestNew['texte'] as String? ?? '',
        );
      }
      _chatInitialized = true;
      setState(() => _unreadMessages = count);
    });
  }

  Future<void> _loadLastSeenTs(String groupeId) async {
    final prefs = await SharedPreferences.getInstance();
    final ms = prefs.getInt('chat_seen_$groupeId');
    if (ms != null && mounted) setState(() => _lastSeenMsgTs = Timestamp.fromMillisecondsSinceEpoch(ms));
  }

  Future<void> _markChatSeen(String groupeId) async {
    final now = Timestamp.now();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('chat_seen_$groupeId', now.millisecondsSinceEpoch);
    if (mounted) setState(() { _unreadMessages = 0; _lastSeenMsgTs = now; });
  }

  void _quitterGroupe() {
    _chatSub?.cancel();
    _groupeStream?.cancel();
    _obsGroupeSub?.cancel();
    _tracesGroupeSub?.cancel();
    _groupePinsSub?.cancel();
    if (_groupeId != null && _monNom != null) {
      GroupeService.quitter(_groupeId!, _monNom!);
    }
    setState(() {
      _groupeActif = false;
      _partagePosition = false;
      _obsPartagees = false;
      _tracesPartages = false;
      _membres = [];
      _obsGroupe = [];
      _tracesGroupe = [];
      _groupePins = [];
    });
    _snack('Groupe quitté', error: true);
  }

  Future<void> _partagerObservations() async {
    final db = FirebaseFirestore.instance;
    final col = db.collection('groupes').doc(_groupeId).collection('observations');
    if (_obsPartagees) {
      final snap = await col.where('nom', isEqualTo: _monNom).get();
      for (final doc in snap.docs) { await doc.reference.delete(); }
      setState(() => _obsPartagees = false);
      _snack('Observations retirées du groupe', error: true);
      return;
    }
    if (_observations.isEmpty) {
      _snack('Aucune observation à partager', error: true);
      return;
    }
    for (final obs in _observations) {
      final pos = obs['pos'] as LatLng;
      await col.add({
        'nom': _monNom,
        'note': obs['note'],
        'lat': pos.latitude,
        'lon': pos.longitude,
        'ts': FieldValue.serverTimestamp(),
      });
    }
    setState(() => _obsPartagees = true);
    _snack('${_observations.length} observation(s) partagée(s)');
  }

  Future<void> _partagerTraces() async {
    final db = FirebaseFirestore.instance;
    final col = db.collection('groupes').doc(_groupeId).collection('traces');
    if (_tracesPartages) {
      final snap = await col.where('nom', isEqualTo: _monNom).get();
      for (final doc in snap.docs) { await doc.reference.delete(); }
      setState(() => _tracesPartages = false);
      _snack('Tracés retirés du groupe', error: true);
      return;
    }
    if (_savedTracks.isEmpty) {
      _snack('Aucun tracé à partager', error: true);
      return;
    }
    for (final track in _savedTracks) {
      await col.add({
        'nom': _monNom,
        'points': track.points
            .map((p) => <String, dynamic>{'lat': p.latitude, 'lon': p.longitude})
            .toList(),
        'date': track.date.toIso8601String(),
        'ts': FieldValue.serverTimestamp(),
      });
    }
    setState(() => _tracesPartages = true);
    _snack('${_savedTracks.length} tracé(s) partagé(s)');
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Dialogs
  // ─────────────────────────────────────────────────────────────────────────
  void _showParcoursDialog() {
    if (!_requirePremium()) return;
    if (!_requireEcoMap()) return;
    // Pre-fetch OSM water uniquement si pas de données eau du territoire
    if (_territoireWater['polys']!.isEmpty && _territoireWater['lines']!.isEmpty) {
      _osmWaterFuture = _fetchOsmWater(
        _mapController.camera.center,
        _distanceParcours * 1200 + 3000,
      );
    }
    double localDist = _distanceParcours;
    double? localWindDeg = _windDeg;
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF2D2D2D),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(16))),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setSheet) => Padding(
          padding: EdgeInsets.fromLTRB(20, 16, 20, 32 + MediaQuery.of(ctx).viewPadding.bottom),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                const Icon(Icons.route_rounded, color: Color(0xFF5A8A1E), size: 20),
                const SizedBox(width: 8),
                const Expanded(child: Text('Générer un parcours',
                    style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.bold))),
                IconButton(
                  icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                  onPressed: () => Navigator.pop(ctx),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                ),
              ]),
              const SizedBox(height: 16),
              Row(mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                const Text('Distance cible',
                    style: TextStyle(color: Colors.white60, fontSize: 13)),
                Text('${localDist.toStringAsFixed(1)} km',
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 15,
                        fontWeight: FontWeight.bold)),
              ]),
              SliderTheme(
                data: SliderThemeData(
                  activeTrackColor: const Color(0xFF5A8A1E),
                  inactiveTrackColor: Colors.white24,
                  thumbColor: const Color(0xFF7DC95E),
                  overlayColor: Colors.transparent,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 8),
                  trackHeight: 3,
                ),
                child: Slider(
                  value: localDist,
                  min: 0.5,
                  max: 5.0,
                  divisions: 18,
                  onChanged: (v) => setSheet(() => localDist = v),
                ),
              ),
              const Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('0.5 km',
                      style: TextStyle(color: Colors.white38, fontSize: 11)),
                  Text('5 km',
                      style: TextStyle(color: Colors.white38, fontSize: 11)),
                ],
              ),
              if (!_isOnline || _windDeg == null) ...[
                const SizedBox(height: 16),
                const Text('Direction du vent (d\'où il vient)',
                    style: TextStyle(color: Colors.white60, fontSize: 13)),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  for (final dir in [
                    ('N', 0.0), ('NE', 45.0), ('E', 90.0), ('SE', 135.0),
                    ('S', 180.0), ('SO', 225.0), ('O', 270.0), ('NO', 315.0),
                  ])
                    GestureDetector(
                      onTap: () => setSheet(() => localWindDeg = dir.$2),
                      child: Container(
                        width: 52, height: 36,
                        decoration: BoxDecoration(
                          color: localWindDeg == dir.$2
                              ? const Color(0xFF5A8A1E)
                              : const Color(0xFF3A3A3A),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: localWindDeg == dir.$2
                                ? const Color(0xFF7DC95E)
                                : Colors.white24,
                          ),
                        ),
                        child: Center(
                          child: Text(dir.$1,
                              style: TextStyle(
                                color: localWindDeg == dir.$2
                                    ? Colors.white
                                    : Colors.white54,
                                fontSize: 13,
                                fontWeight: localWindDeg == dir.$2
                                    ? FontWeight.bold
                                    : FontWeight.normal,
                              )),
                        ),
                      ),
                    ),
                ]),
              ],
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF2D5016),
                    padding: const EdgeInsets.symmetric(vertical: 14),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () {
                    Navigator.pop(ctx);
                    setState(() {
                      _distanceParcours = localDist;
                      _showParcours = false;
                    });
                    _genererParcours(manualWindDeg: localWindDeg);
                  },
                  child: const Text('Générer le parcours',
                      style: TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  String _formatDist(double meters) {
    if (_useImperial) {
      final feet = meters * 3.28084;
      return feet >= 5280
          ? '${(feet / 5280).toStringAsFixed(2)} mi'
          : '${feet.round()} pi';
    }
    return meters >= 1000
        ? '${(meters / 1000).toStringAsFixed(2)} km'
        : '${meters.round()} m';
  }

  String _measureDistanceText() {
    if (_measurePoints.length < 2) return _useImperial ? '— pi' : '— m';
    double total = 0;
    for (int i = 0; i < _measurePoints.length - 1; i++) {
      total += const Distance().as(LengthUnit.Meter, _measurePoints[i], _measurePoints[i + 1]);
    }
    return _formatDist(total);
  }

  double _trackDistanceM(List<LatLng> pts) {
    double total = 0;
    for (int i = 0; i < pts.length - 1; i++) {
      final a = pts[i]; final b = pts[i + 1];
      final c = cos(a.latitude * pi / 180);
      total += sqrt(pow((b.latitude - a.latitude) * 111000, 2) +
                    pow((b.longitude - a.longitude) * 111000 * c, 2));
    }
    return total;
  }

  void _showTrackPopup(int idx) {
    final track = _savedTracks[idx];
    final d = track.date;
    final dateLabel =
        '${d.day.toString().padLeft(2, '0')}/${d.month.toString().padLeft(2, '0')}/${d.year}  '
        '${d.hour.toString().padLeft(2, '0')}h${d.minute.toString().padLeft(2, '0')}';
    final distM = _trackDistanceM(track.points);
    final distStr = _formatDist(distM);
    showDialog(
      context: context,
      barrierColor: Colors.black54,
      builder: (_) => Dialog(
        backgroundColor: const Color(0xFF1C1C1C),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 52, height: 52,
                decoration: BoxDecoration(
                  color: const Color(0xFF4A90E2).withOpacity(0.15),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.route_rounded,
                    color: Color(0xFF4A90E2), size: 26),
              ),
              const SizedBox(height: 10),
              if (track.nom.isNotEmpty)
                Text(track.nom,
                    style: const TextStyle(color: Colors.white,
                        fontSize: 15, fontWeight: FontWeight.bold)),
              const SizedBox(height: 2),
              Text(dateLabel,
                  style: const TextStyle(color: Colors.white54, fontSize: 12)),
              const SizedBox(height: 4),
              Text('$distStr · ${track.points.length} points',
                  style: const TextStyle(color: Colors.white38, fontSize: 12)),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: TextButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    final ctrl = TextEditingController(text: track.nom);
                    showDialog(
                      context: context,
                      builder: (_) => AlertDialog(
                        backgroundColor: const Color(0xFF1C1C1C),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                        title: const Text('Renommer', style: TextStyle(color: Colors.white, fontSize: 16)),
                        content: TextField(
                          controller: ctrl,
                          autofocus: true,
                          style: const TextStyle(color: Colors.white),
                          decoration: InputDecoration(
                            filled: true,
                            fillColor: const Color(0xFF2A2A2A),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                          ),
                        ),
                        actions: [
                          TextButton(onPressed: () => Navigator.pop(context),
                              child: const Text('Annuler', style: TextStyle(color: Colors.white38))),
                          TextButton(
                            onPressed: () {
                              Navigator.pop(context);
                              if (ctrl.text.trim().isNotEmpty) _renameTrack(idx, ctrl.text.trim());
                            },
                            child: const Text('OK', style: TextStyle(color: Color(0xFFFF6B35))),
                          ),
                        ],
                      ),
                    );
                  },
                  icon: const Icon(Icons.edit_outlined, size: 16, color: Colors.white54),
                  label: const Text('Renommer', style: TextStyle(color: Colors.white54, fontSize: 13)),
                ),
              ),
              SizedBox(
                width: double.infinity,
                child: TextButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    _deleteTrack(idx);
                  },
                  icon: const Icon(Icons.delete_outline, size: 16, color: Colors.white38),
                  label: const Text('Supprimer', style: TextStyle(color: Colors.white38, fontSize: 13)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Utilitaires UI
  // ─────────────────────────────────────────────────────────────────────────
  bool _requireEcoMap() {
    final features = (geoJson['features'] as List?) ?? [];
    if (features.isNotEmpty) return true;
    _layersGlowCtrl.repeat(reverse: true);
    Future.delayed(const Duration(seconds: 4), () {
      if (mounted) _layersGlowCtrl.stop();
    });
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (_) => Container(
        margin: const EdgeInsets.all(12),
        padding: const EdgeInsets.all(20),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0xFF4CAF50).withOpacity(0.5)),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Text('🌲', style: TextStyle(fontSize: 24)),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Prépare ton territoire !', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w800)),
                    SizedBox(height: 2),
                    Text('Étape 1 pour trouver les spots 🫎', style: TextStyle(color: Color(0xFF81C784), fontSize: 12)),
                  ],
                ),
              ),
            ]),
            const SizedBox(height: 12),
            const Text(
              'Hotspots, salines et parcours utilisent ta carte écoforestière pour analyser le couvert forestier.\n\nTélécharge ton territoire une seule fois — tout fonctionne ensuite hors réseau, même au fond du bois.',
              style: TextStyle(color: Colors.white60, fontSize: 13, height: 1.5),
            ),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton.icon(
                onPressed: () {
                  Navigator.pop(context);
                  Navigator.push(context, MaterialPageRoute(
                    builder: (_) => TerritoireDownloadPage(
                      initialCenter: _mapController.camera.center,
                      initialZoom: _mapController.camera.zoom,
                      satUrlTemplate: null,
                      satSource: null,
                      mapboxToken: _mapboxToken,
                      ecoOnly: true,
                    ),
                  )).then((_) => _reloadTerritoire());
                },
                icon: const Text('🗺️', style: TextStyle(fontSize: 16)),
                label: const Text('Préparer mon territoire', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4CAF50),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Plus tard', style: TextStyle(color: Colors.white38, fontSize: 13)),
              ),
            ),
          ],
        ),
      ),
    );
    return false;
  }

  // Retourne true si premium, sinon affiche le dialog d'upgrade
  bool _requirePremium() {
    if (PremiumService.isPremium) return true;
    showDialog(
      context: context,
      builder: (_) => const PremiumPopup(),
    );
    return false;
  }

  void _showChatBanner(String nom, String texte) {
    if (!mounted) return;
    HapticFeedback.mediumImpact();
    _toastEntry?.remove();
    _toastEntry = OverlayEntry(
      builder: (_) => Positioned(
        top: MediaQuery.of(context).padding.top + 12,
        left: 16, right: 16,
        child: Material(
          color: Colors.transparent,
          child: GestureDetector(
            onTap: () {
              _toastEntry?.remove();
              _toastEntry = null;
              if (_groupeId == null || _monNom == null) return;
              _markChatSeen(_groupeId!);
              Navigator.push(context, MaterialPageRoute(
                builder: (_) => ChatPage(groupeId: _groupeId!, monNom: _monNom!),
              ));
            },
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: const Color(0xFF2D2D2D),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFFF6B35).withOpacity(0.6)),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 12, offset: const Offset(0, 4))],
              ),
              child: Row(children: [
                const Icon(Icons.chat_bubble_rounded, color: Color(0xFFFF6B35), size: 18),
                const SizedBox(width: 10),
                Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(nom, style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                    if (texte.isNotEmpty)
                      Text(texte, style: const TextStyle(color: Colors.white60, fontSize: 12),
                          maxLines: 1, overflow: TextOverflow.ellipsis),
                  ],
                )),
                const Icon(Icons.chevron_right, color: Colors.white38, size: 18),
              ]),
            ),
          ),
        ),
      ),
    );
    Overlay.of(context).insert(_toastEntry!);
    Future.delayed(const Duration(seconds: 5), () {
      _toastEntry?.remove();
      _toastEntry = null;
    });
  }

  void _snack(String msg, {bool error = false}) {
    if (!mounted) return;
    _toastEntry?.remove();
    _toastEntry = OverlayEntry(
      builder: (_) => _AppToast(
        msg: msg,
        error: error,
        onDone: () { _toastEntry?.remove(); _toastEntry = null; },
      ),
    );
    Overlay.of(context).insert(_toastEntry!);
  }

  void _snackAvecReglages(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Row(
          children: [
            const Icon(Icons.location_off_rounded, color: Color(0xFFFF6B35), size: 18),
            const SizedBox(width: 10),
            Expanded(child: Text(msg, style: const TextStyle(color: Colors.white, fontSize: 13))),
          ],
        ),
        backgroundColor: const Color(0xFF2D2D2D),
        action: SnackBarAction(
          label: 'Réglages',
          textColor: const Color(0xFFFF6B35),
          onPressed: () => Geolocator.openAppSettings(),
        ),
        duration: const Duration(seconds: 6),
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: const BorderSide(color: Color(0xFFFF6B35), width: 1),
        ),
      ),
    );
  }

  Widget _inputField(TextEditingController ctrl, String label) {
    return TextField(
      controller: ctrl,
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: const TextStyle(color: Colors.white54),
        enabledBorder: const UnderlineInputBorder(
            borderSide: BorderSide(color: Color(0xFFFF6B35))),
        focusedBorder: const UnderlineInputBorder(
            borderSide: BorderSide(color: Color(0xFFFF6B35))),
      ),
    );
  }

  Widget _groupeTile(IconData icon, String titre, String sous,
      VoidCallback onTap, {int badge = 0}) {
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Container(
        width: 40, height: 40,
        decoration: BoxDecoration(
          color: const Color(0xFF4A90E2).withOpacity(0.15),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Icon(icon, color: const Color(0xFF4A90E2), size: 22),
      ),
      title: Text(titre,
          style: const TextStyle(color: Colors.white, fontSize: 14)),
      subtitle: Text(sous,
          style: const TextStyle(color: Colors.white38, fontSize: 11)),
      trailing: badge > 0
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
              decoration: BoxDecoration(
                color: Colors.red,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text('$badge',
                  style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: FontWeight.bold)),
            )
          : const Icon(Icons.chevron_right, color: Colors.white24, size: 18),
      onTap: onTap,
    );
  }

  Widget _navBtn(IconData icon, String label, VoidCallback onTap,
      {Color color = const Color(0xFFBDBDBD), Color? badgeColor, int badgeCount = 0}) {
    return GestureDetector(
      onTap: () {
        setState(() { _showActionPanel = false; _showNavPanel = false; });
        onTap();
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Container(
                width: 46, height: 46,
                decoration: BoxDecoration(
                  color: color.withOpacity(0.15),
                  borderRadius: BorderRadius.circular(23),
                  border: Border.all(color: color.withOpacity(0.45), width: 1.5),
                ),
                child: Icon(icon, color: color, size: 22),
              ),
              if (badgeColor != null)
                Positioned(
                  top: badgeCount > 0 ? -5 : 1,
                  right: badgeCount > 0 ? -5 : 1,
                  child: badgeCount > 0
                    ? Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
                        decoration: BoxDecoration(
                          color: badgeColor,
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFF1A1A1A), width: 1.5),
                        ),
                        child: Text(
                          badgeCount > 9 ? '9+' : '$badgeCount',
                          style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                        ),
                      )
                    : Container(
                    width: 12, height: 12,
                    decoration: BoxDecoration(
                      color: badgeColor,
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFF1A1A1A), width: 1.5),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(label, style: TextStyle(color: color.withOpacity(0.8), fontSize: 10)),
        ],
      ),
    );
  }

  // ─────────────────────────────────────────────────────────────────────────
  // Build
  // ─────────────────────────────────────────────────────────────────────────
  @override
  Widget build(BuildContext context) {
    final bottomPad = MediaQuery.of(context).padding.bottom;
    return Scaffold(
      backgroundColor: const Color(0xFF1A1A1A),
      body: Padding(
        padding: EdgeInsets.only(bottom: bottomPad),
        child: Stack(
        children: [
          _buildMap(),
          _buildCrosshair(),
          _buildStatusBarOverlay(),
          if (_showParcours) _buildParcoursBanner(),
          if (_selectedCadastreLot != null) _buildSelectedLotPanel(),
          _buildActionPanel(),
          _buildNavPanel(),
          if (_refreshingSouilles)
            Positioned(
              top: MediaQuery.of(context).padding.top,
              left: 0, right: 0,
              child: LinearProgressIndicator(
                minHeight: 4,
                backgroundColor: Colors.black26,
                valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF29B6F6)),
              ),
            ),
          if (_showCoach)
            Positioned.fill(
              child: CoachMarkOverlay(
                onDone: () => setState(() {
                  _showCoach = false;
                  _showActionPanel = false;
                  _showNavPanel = false;
                }),
              ),
            ),
          if (!_isOnline && _showOfflineBanner) _buildOfflineBanner(),
          if (_isOnline && _territoireCheckDone && _polygonsCache.isEmpty && _showDownloadTip) _buildDownloadTip(),
          if (_measuringMode) Positioned(
            top: MediaQuery.of(context).padding.top + 64,
            left: 16, right: 16,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A).withOpacity(0.92),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFFFEB3B).withOpacity(0.6)),
              ),
              child: Row(children: [
                const Icon(Icons.straighten, color: Color(0xFFFFEB3B), size: 18),
                const SizedBox(width: 8),
                Text(
                  _measurePoints.length < 2
                      ? 'Touche la carte pour placer des points'
                      : _measureDistanceText(),
                  style: const TextStyle(color: Colors.white, fontSize: 14, fontWeight: FontWeight.w600),
                ),
                const Spacer(),
                GestureDetector(
                  onTap: () async {
                    setState(() => _useImperial = !_useImperial);
                    final p = await SharedPreferences.getInstance();
                    p.setBool('use_imperial', _useImperial);
                  },
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: Colors.white10,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      _useImperial ? 'pi' : 'm',
                      style: const TextStyle(color: Color(0xFFFFEB3B), fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                if (_measurePoints.isNotEmpty)
                  GestureDetector(
                    onTap: () => setState(() => _measurePoints.clear()),
                    child: const Icon(Icons.refresh, color: Colors.white54, size: 20),
                  ),
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () => setState(() { _measuringMode = false; _measurePoints.clear(); }),
                  child: const Icon(Icons.close, color: Colors.white54, size: 20),
                ),
              ]),
            ),
          ),
          if (_showLayerPanel) _buildLayerPanel(),
          if (_downloadingZone) Positioned(
            bottom: 130,
            left: 16, right: 16,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A).withOpacity(0.95),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF4CAF50).withOpacity(0.5)),
              ),
              child: Row(children: [
                SizedBox(
                  width: 18, height: 18,
                  child: CircularProgressIndicator(
                    value: _zoneProgress,
                    strokeWidth: 2,
                    color: const Color(0xFF4CAF50),
                    backgroundColor: Colors.white12,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(_zoneStatus,
                    style: const TextStyle(color: Colors.white70, fontSize: 12))),
              ]),
            ),
          ),
          Positioned(
            bottom: 20,
            left: 16,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                IgnorePointer(
                  child: Opacity(
                    opacity: 0.42,
                    child: Image.asset('assets/logo.png', width: 100),
                  ),
                ),
                const SizedBox(height: 4),
                ScaleBar(zoom: _mapZoom, lat: _mapLat),
              ],
            ),
          ),
          _buildZoomControls(),
          if (_windDeg != null) _buildWindIndicator(),
          _buildNorthIndicator(),
        ],
        ),
      ),
    );
  }

  // ── Carte ──────────────────────────────────────────────────────────────
  Widget _buildMap() {
    return FlutterMap(
      mapController: _mapController,
      options: MapOptions(
        initialCenter: const LatLng(48.2917, -71.322),
        initialZoom: 13,
        minZoom: 5,
        maxZoom: 22,
        onTap: (_, point) => _handleMapTap(point),
        onPositionChanged: (pos, hasGesture) {
          if (!mounted) return;
          if (hasGesture) {
            _followingLocation = false;
            if (!_isGesturing) setState(() => _isGesturing = true);
            _gestureEndTimer?.cancel();
            _gestureEndTimer = Timer(const Duration(milliseconds: 250), () {
              if (mounted) setState(() => _isGesturing = false);
            });
          }
          final newZoom = pos.zoom;
          final newLat = pos.center.latitude;
          if ((newZoom - _mapZoom).abs() > 0.1 ||
              (newLat - _mapLat).abs() > 0.001) {
            _zoomDebounce?.cancel();
            _zoomDebounce = Timer(const Duration(milliseconds: 150), () {
              if (mounted) setState(() { _mapZoom = newZoom; _mapLat = newLat; });
            });
          }
          if (_showHotspots) {
            _hotspotDebounce?.cancel();
            _hotspotDebounce =
                Timer(const Duration(milliseconds: 600), () {
              if (mounted) setState(() => _hotspots = _computeHotspots());
            });
          }
          if (_showPinchPoints) {
            _pinchDebounce?.cancel();
            _pinchDebounce = Timer(const Duration(milliseconds: 800), _refreshPinchPoints);
          }
          if (_showSalines) {
            _salineDebounce?.cancel();
            _salineDebounce = Timer(const Duration(milliseconds: 800), _refreshSalines);
          }
          if (_showSouilles) {
            _souilleDebounce?.cancel();
            _souilleDebounce = Timer(const Duration(milliseconds: 1000), _refreshSouilles);
          }
          if (_showRoads && _rawRoadSegs.isNotEmpty) {
            _roadsDebounce?.cancel();
            _roadsDebounce = Timer(const Duration(milliseconds: 400), () {
              _rebuildRoadPolylines();
              _fetchOsmRoads();
            });
          }
          if (_showTerresPrivees) {
            if (newZoom < 13.0 && _cadastreRings.isNotEmpty) {
              setState(() { _cadastreRings = []; _cadastreNoLots = []; });
            } else if (newZoom >= 13.0) {
              _fetchCadastre();
            }
          }
        },
      ),
      children: [
        const SizedBox.expand(child: ColoredBox(color: Color(0xFF111111))),
        TileLayer(
          key: ValueKey('$_satellite-$_satSource-${_isOnline ? 1 : 0}'),
          urlTemplate: _satellite
              ? (_satSource == 'mern'
                  ? 'https://servicesmatriciels.mern.gouv.qc.ca/erdas-iws/ogc/wmts/Imagerie_Continue?layer=Imagerie_GQ&style=default&tilematrixset=GoogleMapsCompatibleExt2:epsg:3857&Service=WMTS&Request=GetTile&Version=1.0.0&Format=image/jpeg&TileMatrix={z}&TileCol={x}&TileRow={y}'
                  : _satSource == 'esri'
                      ? 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}'
                      : _satSource == 'sentinel'
                          ? 'https://tiles.maps.eox.at/wmts/1.0.0/s2cloudless-2023_3857/default/g/{z}/{y}/{x}.jpg'
                          : _satSource == 'topo'
                              ? 'https://tile.opentopomap.org/{z}/{x}/{y}.png'
                              : 'https://api.mapbox.com/styles/v1/mapbox/satellite-v9/tiles/{z}/{x}/{y}?access_token=$_mapboxToken')
              : 'https://tile.thunderforest.com/outdoors/{z}/{x}/{y}.png?apikey=d88913576420453eba7e0fce922c0c08',
          userAgentPackageName: 'com.bastienbouchard.ecomap',
          maxNativeZoom: _isOnline ? 19 : 17,
          maxZoom: 22,
          keepBuffer: 8,
          panBuffer: 6,
          tileProvider: _satelliteTileProvider,
          tileBuilder: (context, child, tile) {
            if (tile.loadError) {
              if (_satSource == 'mern') {
                _mernTileErrors++;
                if (_mernTileErrors >= 4) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && _satSource == 'mern') {
                      setState(() { _satSource = 'esri'; _mernTileErrors = 0; });
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text('MRNF QC indisponible — basculé vers ESRI'),
                        duration: Duration(seconds: 3),
                      ));
                    }
                  });
                }
              } else if (!_satellite && !_useFallbackBasemap) {
                _maptilerErrors++;
                if (_maptilerErrors >= 6) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted && !_useFallbackBasemap) {
                      setState(() { _useFallbackBasemap = true; _maptilerErrors = 0; });
                    }
                  });
                }
              }
              return const ColoredBox(color: Color(0xFF111111));
            }
            return child;
          },
        ),
        Opacity(
          opacity: _ecoOpacity,
          child: TileLayer(
            tileProvider: _mbtilesTileProvider,
            minNativeZoom: mbtilesMinZoom,
            maxNativeZoom: mbtilesMaxZoom,
          ),
        ),
        if (_showTWI)
          Opacity(
            opacity: _twiOpacity,
            child: TileLayer(
              wmsOptions: WMSTileLayerOptions(
                baseUrl: 'https://geoegl.msp.gouv.qc.ca/ws/mffpecofor.fcgi?',
                layers: const ['lidar_twi'],
                format: 'image/png',
                transparent: true,
                version: '1.3.0',
              ),
              userAgentPackageName: 'com.bastienbouchard.ecomap',
            ),
          ),
        for (final pdfLayer in _pdfLayers)
          if (pdfLayer.visible)
            OverlayImageLayer(
              overlayImages: [
                RotatedOverlayImage(
                  topLeftCorner: LatLng(pdfLayer.tlLat, pdfLayer.tlLon),
                  bottomLeftCorner: LatLng(pdfLayer.blLat, pdfLayer.blLon),
                  bottomRightCorner: LatLng(pdfLayer.brLat, pdfLayer.brLon),
                  imageProvider: FileImage(File(pdfLayer.imagePath)),
                  opacity: pdfLayer.opacity,
                ),
              ],
            ),
        if (_showTerresPrivees && _cadastreRings.isNotEmpty) ...[
          if (_ecoOpacity > 0)
            PolygonLayer(
              simplificationTolerance: 0,
              polygons: _cadastreRings.asMap().entries.map((e) {
                final selected = e.key == _selectedCadastreLot;
                return Polygon(
                  points: e.value,
                  color: Colors.transparent,
                  borderColor: Colors.white.withOpacity(0.85),
                  borderStrokeWidth: selected ? 5.0 : 3.0,
                );
              }).toList(),
            ),
          PolygonLayer(
            simplificationTolerance: 0,
            polygons: _cadastreRings.asMap().entries.map((e) {
              final selected = e.key == _selectedCadastreLot;
              final onEco = _ecoOpacity > 0;
              return Polygon(
                points: e.value,
                color: selected
                    ? (onEco
                        ? Colors.black.withOpacity(0.12)
                        : const Color(0xFFFF6B35).withOpacity(0.25))
                    : Colors.transparent,
                borderColor: onEco ? Colors.black : const Color(0xFFFF6B35),
                borderStrokeWidth: onEco
                    ? (selected ? 2.5 : 1.8)
                    : (selected ? 2.5 : 1.2),
              );
            }).toList(),
          ),
        ],
        if (_polygonsCache.isNotEmpty && _mapZoom >= 11 && _ecoOpacity > 0 && !_isGesturing)
          Opacity(
            opacity: _ecoOpacity,
            child: PolygonLayer(
                polygons: _polygonsCache,
                simplificationTolerance: 0.5),
          ),
        if (_showPolygonLabels && _polygonLabels.isNotEmpty && _mapZoom >= 14 && _ecoOpacity > 0 && !_isGesturing)
          Opacity(
            opacity: _ecoOpacity,
            child: MarkerLayer(
              markers: _polygonLabels
                  .where((l) => _mapZoom >= (l['minZoom'] as int? ?? 16))
                  .map((l) => Marker(
                        point: LatLng(l['lat'] as double, l['lon'] as double),
                        width: 90, height: 26,
                        child: GestureDetector(
                          onTap: () {
                            final full = l['full'] as String?;
                            if (full == null || full.isEmpty) return;
                            showModalBottomSheet(
                              context: context,
                              backgroundColor: const Color(0xFF1A1A1A),
                              shape: const RoundedRectangleBorder(
                                borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                              ),
                              builder: (_) => Padding(
                                padding: const EdgeInsets.all(20),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(full,
                                      style: const TextStyle(color: Colors.white, fontSize: 15, height: 1.6)),
                                    const SizedBox(height: 12),
                                    Text('Code: ${l['label']}',
                                      style: const TextStyle(color: Colors.white38, fontSize: 12)),
                                  ],
                                ),
                              ),
                            );
                          },
                          child: Text(l['label'] as String,
                            style: const TextStyle(
                              fontSize: 13,
                              color: Colors.white,
                              fontWeight: FontWeight.bold,
                              shadows: [
                                Shadow(color: Colors.black, blurRadius: 4),
                                Shadow(color: Colors.black, blurRadius: 8),
                              ],
                            ),
                            textAlign: TextAlign.center,
                            overflow: TextOverflow.clip,
                          ),
                        ),
                      ))
                  .toList()),
          ),
        if (_showRoads && _roadPolylines.isNotEmpty && _mapZoom >= 10)
          PolylineLayer(polylines: _roadPolylines),
        if (_showParcours && _parcours.isNotEmpty)
          PolylineLayer(polylines: [
            Polyline(
              points: _parcours,
              color: const Color(0xFFFF6B35),
              strokeWidth: 7,
              borderColor: Colors.white,
              borderStrokeWidth: 2,
            ),
          ]),
        if (_monTraceVisible && _savedTracks.isNotEmpty)
          PolylineLayer(
            polylines: _savedTracks.asMap().entries.map((e) => Polyline(
              points: e.value.points,
              color: const Color(0xFF4A90E2),
              strokeWidth: 4,
              borderColor: Colors.white,
              borderStrokeWidth: 1.5,
            )).toList(),
          ),
        if (_monTraceVisible && _savedTracks.isNotEmpty)
          MarkerLayer(
            markers: _savedTracks.asMap().entries.map((e) {
              final idx = e.key;
              final pts = e.value.points;
              return Marker(
                point: pts.first,
                width: 36, height: 36,
                child: GestureDetector(
                  onTap: () => _showTrackPopup(idx),
                  child: Container(
                    decoration: BoxDecoration(
                      color: const Color(0xFF1A1A1A),
                      shape: BoxShape.circle,
                      border: Border.all(
                          color: const Color(0xFF4A90E2), width: 2),
                      boxShadow: [
                        BoxShadow(
                            color: Colors.black.withOpacity(0.4),
                            blurRadius: 4)
                      ],
                    ),
                    child: const Center(
                      child: Icon(Icons.route_rounded,
                          color: Color(0xFF4A90E2), size: 16),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        if (_monTraceVisible && _trackPoints.length >= 2)
          PolylineLayer(polylines: [
            Polyline(
              points: _trackPoints,
              color: const Color(0xFFFF6B35),
              strokeWidth: 6,
              borderColor: Colors.white,
              borderStrokeWidth: 2,
            ),
          ]),
        if (_mesObsVisible && _observations.isNotEmpty) _buildObservationMarkers(),
        if (_pinnedPoints.isNotEmpty || (_groupeObsVisible && _groupePins.isNotEmpty)) _buildPinnedLayer(),
        if (_measuringMode && _measurePoints.length >= 2)
          PolylineLayer(polylines: [
            Polyline(
              points: _measurePoints,
              color: const Color(0xFFFFEB3B),
              strokeWidth: 2.5,
              borderColor: Colors.black45,
              borderStrokeWidth: 1,
            ),
          ]),
        if (_measuringMode && _measurePoints.isNotEmpty)
          MarkerLayer(markers: _measurePoints.asMap().entries.map((e) => Marker(
            point: e.value,
            width: 18, height: 18,
            child: Container(
              decoration: BoxDecoration(
                color: e.key == 0
                    ? const Color(0xFF4CAF50)
                    : e.key == _measurePoints.length - 1
                        ? const Color(0xFFFFEB3B)
                        : Colors.white,
                shape: BoxShape.circle,
                border: Border.all(color: Colors.black54, width: 2),
              ),
            ),
          )).toList()),
        if (_coordPreview != null) MarkerLayer(markers: [
          Marker(
            point: _coordPreview!,
            width: 36, height: 44,
            child: GestureDetector(
              onTap: () => _showCoordPreviewDialog(_coordPreview!),
              child: _pinMarker('coordonnees'),
            ),
          ),
        ]),
        if (_showHotspots && _hotspots.isNotEmpty) _buildHotspotHalos(),
        if (_showHotspots && _hotspots.isNotEmpty) _buildHotspotMarkers(),
        if (_showPinchPoints && _pinchPoints.isNotEmpty)
          _buildPinchMarkers(),
        if (_showSalines && _salines.isNotEmpty)
          _buildSalineMarkers(),
        if (_showSouilles && _souilleSpots.isNotEmpty)
          _buildSouilleMarkers(),
        if (_groupeActif && _tracesGroupeVisible && _tracesGroupe.isNotEmpty)
          _buildGroupeTracePolylines(),
        if (_groupeActif && _tracesGroupeVisible && _tracesGroupe.isNotEmpty)
          _buildGroupeTraceLabels(),
        if (_groupeActif && _groupeObsVisible && _obsGroupe.isNotEmpty)
          _buildGroupeObsMarkers(),
        if (_groupeActif && _membres.isNotEmpty) _buildMembreMarkers(),
        _buildCurrentPositionMarker(),
      ],
    );
  }

  void _ouvrirMenuMembres() {
    // Collecte tous les noms connus dans le groupe
    final Set<String> tousLesNoms = {
      ..._membres.map((m) => m.nom),
      ..._obsGroupe.map((o) => o['nom'] as String),
      ..._tracesGroupe.map((t) => t['nom'] as String? ?? ''),
      ..._groupePins.map((p) => p['nom'] as String? ?? ''),
    }..removeWhere((n) => n.isEmpty || n == _monNom);

    if (tousLesNoms.isEmpty) {
      _snack('Aucun partenaire dans le groupe pour l\'instant');
      return;
    }

    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setLocal) {
          void toggle(String nom) {
            setState(() {
              if (_chasseursMasques.contains(nom)) {
                _chasseursMasques.remove(nom);
              } else {
                _chasseursMasques.add(nom);
              }
            });
            setLocal(() {});
          }

          return SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(height: 12),
              Container(
                  width: 36, height: 4,
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2))),
              const SizedBox(height: 16),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(children: [
                  const Icon(Icons.people_alt_rounded, color: Color(0xFF4A90E2), size: 18),
                  const SizedBox(width: 8),
                  const Expanded(
                    child: Text('Visibilité des membres',
                        style: TextStyle(color: Colors.white, fontSize: 15,
                            fontWeight: FontWeight.bold)),
                  ),
                  if (_chasseursMasques.isNotEmpty)
                    TextButton(
                      onPressed: () {
                        setState(() => _chasseursMasques.clear());
                        setLocal(() {});
                      },
                      child: const Text('Tout afficher',
                          style: TextStyle(color: Color(0xFF4A90E2), fontSize: 12)),
                    ),
                ]),
              ),
              const SizedBox(height: 4),
              const Divider(color: Colors.white12),
              ...tousLesNoms.map((nom) {
                final visible = !_chasseursMasques.contains(nom);
                final color = _colorForNom(nom);
                return InkWell(
                  onTap: () => toggle(nom),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 11),
                    child: Row(children: [
                      Container(
                        width: 34, height: 34,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: visible ? color.withOpacity(0.2) : Colors.white10,
                          border: Border.all(
                              color: visible ? color : Colors.white24, width: 2),
                        ),
                        child: Center(
                          child: Text(nom[0].toUpperCase(),
                              style: TextStyle(
                                  color: visible ? color : Colors.white24,
                                  fontWeight: FontWeight.bold,
                                  fontSize: 14)),
                        ),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Text(nom,
                            style: TextStyle(
                                color: visible ? Colors.white : Colors.white38,
                                fontSize: 14,
                                fontWeight: FontWeight.w500)),
                      ),
                      Switch(
                        value: visible,
                        onChanged: (_) => toggle(nom),
                        activeColor: color,
                        inactiveThumbColor: Colors.white24,
                        inactiveTrackColor: Colors.white12,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ]),
                  ),
                );
              }),
              const SizedBox(height: 8),
            ]),
          );
        },
      ),
    );
  }

  void _ouvrirMenuMasquage() {
    showModalBottomSheet(
      context: context,
      backgroundColor: const Color(0xFF1E1E1E),
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (_) => StatefulBuilder(
        builder: (ctx, setLocal) {
          void toggle(VoidCallback fn) {
            fn();
            setLocal(() {});
            setState(() {});
          }

          Widget row(String label, String sub, bool val, VoidCallback onTap) =>
              InkWell(
                onTap: () => toggle(onTap),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                  child: Row(children: [
                    Icon(
                      val ? Icons.visibility_rounded : Icons.visibility_off_rounded,
                      color: val ? const Color(0xFFFF6B35) : Colors.white24,
                      size: 22,
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(label,
                            style: TextStyle(
                                color: val ? Colors.white : Colors.white38,
                                fontSize: 14,
                                fontWeight: FontWeight.w600)),
                        Text(sub,
                            style: const TextStyle(color: Colors.white38, fontSize: 12)),
                      ]),
                    ),
                    Switch(
                      value: val,
                      onChanged: (_) => toggle(onTap),
                      activeColor: const Color(0xFFFF6B35),
                      inactiveThumbColor: Colors.white24,
                      inactiveTrackColor: Colors.white12,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ]),
                ),
              );

          return SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(height: 12),
              Container(
                  width: 36, height: 4,
                  decoration: BoxDecoration(
                      color: Colors.white24,
                      borderRadius: BorderRadius.circular(2))),
              const SizedBox(height: 16),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 20),
                child: Row(children: [
                  Icon(Icons.visibility_rounded, color: Color(0xFFFF6B35), size: 18),
                  SizedBox(width: 8),
                  Text('Visibilité',
                      style: TextStyle(color: Colors.white, fontSize: 15,
                          fontWeight: FontWeight.bold)),
                ]),
              ),
              const SizedBox(height: 8),
              const Divider(color: Colors.white12),
              row('Mes observations', 'Frottages, souilles, traces…',
                  _mesObsVisible, () => _mesObsVisible = !_mesObsVisible),
              row('Observations du groupe', 'Obs. partagées par les partenaires',
                  _groupeObsVisible, () => _groupeObsVisible = !_groupeObsVisible),
              row('Mes tracés GPS', 'Tracé en cours et tracés sauvegardés',
                  _monTraceVisible, () => _monTraceVisible = !_monTraceVisible),
              row('Tracés du groupe', 'Trajets GPS de tes partenaires',
                  _tracesGroupeVisible, () => _tracesGroupeVisible = !_tracesGroupeVisible),
              const SizedBox(height: 8),
            ]),
          );
        },
      ),
    );
  }

  // ── Markers ─────────────────────────────────────────────────────────────
  MarkerLayer _buildObservationMarkers() {
    return MarkerLayer(
      markers: _observations.asMap().entries.map((entry) {
        final idx = entry.key;
        final obs = entry.value;
        final pos = obs['pos'] as LatLng;
        final note = obs['note'] as String;
        final isNew = idx == _newObsIdx;
        Widget markerBall = Container(
          width: 44, height: 44,
          decoration: BoxDecoration(
            color: Colors.transparent,
            shape: BoxShape.circle,
            border: Border.all(color: const Color(0xFFFF6B35), width: 2),
            boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 4)],
          ),
          child: Center(child: obsIcon(note, size: 30)),
        );
        if (isNew) {
          markerBall = TweenAnimationBuilder<double>(
            tween: Tween(begin: 0.0, end: 1.0),
            duration: const Duration(milliseconds: 650),
            curve: Curves.elasticOut,
            builder: (_, v, child) => Transform.scale(scale: v, child: child),
            child: markerBall,
          );
        }
        return Marker(
          point: pos,
          width: 52, height: 52,
          child: GestureDetector(
            onTap: () {
              final dt = obs['time'] as DateTime;
              final parts = note.trim().split(' ');
              final label = parts.length > 1 ? parts.sublist(1).join(' ') : parts.first;
              final dateStr =
                '${dt.day.toString().padLeft(2, '0')}/'
                '${dt.month.toString().padLeft(2, '0')}/'
                '${dt.year}';
              showDialog(
                context: context,
                barrierColor: Colors.black54,
                builder: (_) => Dialog(
                  backgroundColor: const Color(0xFF1C1C1C),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(20)),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(24, 28, 24, 20),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        obsIcon(note, size: 52),
                        const SizedBox(height: 10),
                        if (obs['name'] != null && (obs['name'] as String).isNotEmpty) ...[
                          Text(obs['name'] as String,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 17,
                                  fontWeight: FontWeight.bold)),
                          const SizedBox(height: 2),
                          Text(label,
                              style: const TextStyle(
                                  color: Colors.white54, fontSize: 13)),
                        ] else
                          Text(label,
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 17,
                                  fontWeight: FontWeight.bold)),
                        const SizedBox(height: 4),
                        Text(dateStr,
                            style: const TextStyle(
                                color: Colors.white38, fontSize: 12)),
                        const SizedBox(height: 16),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 10),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.05),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: _coordsWidget(pos),
                        ),
                        const SizedBox(height: 20),
                        Row(children: [
                          Expanded(
                            child: TextButton.icon(
                              onPressed: () {
                                _deleteObservation(idx);
                                Navigator.pop(context);
                              },
                              icon: const Icon(Icons.delete_outline,
                                  size: 16, color: Colors.white38),
                              label: const Text('Supprimer',
                                  style: TextStyle(
                                      color: Colors.white38, fontSize: 13)),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: () {
                                Navigator.pop(context);
                                Navigator.push(context,
                                    MaterialPageRoute(builder: (_) =>
                                        NavigationPage(
                                          parcours: [_currentPosition, pos],
                                          score: 0, windDeg: _windDeg,
                                        )));
                              },
                              icon: const Icon(Icons.navigation, size: 16),
                              label: const Text('Naviguer'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFFFF6B35),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(
                                    vertical: 12),
                                shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(10)),
                              ),
                            ),
                          ),
                        ]),
                      ],
                    ),
                  ),
                ),
              );
            },
            child: markerBall,
          ),
        );
      }).toList(),
    );
  }

  CircleLayer _buildHotspotHalos() {
    final circles = <CircleMarker>[];
    for (int i = 0; i < _hotspots.length; i++) {
      final pos = _hotspots[i];
      final score = i < _hotspotInfos.length ? _hotspotInfos[i].score : 0;
      final t = (score / 25.0).clamp(0.0, 1.0);
      final color = score >= 18
          ? const Color(0xFFFF3D00)
          : score >= 13
              ? const Color(0xFFFF6B35)
              : const Color(0xFFFFB347);
      final outerR = 150.0 + t * 250.0;
      final midR   = outerR * 0.56;
      final innerR = outerR * 0.23;
      circles.addAll([
        CircleMarker(point: pos, radius: outerR, useRadiusInMeter: true,
            color: color.withOpacity(0.05 + t * 0.04), borderStrokeWidth: 0),
        CircleMarker(point: pos, radius: midR, useRadiusInMeter: true,
            color: color.withOpacity(0.12 + t * 0.08), borderStrokeWidth: 0),
        CircleMarker(point: pos, radius: innerR, useRadiusInMeter: true,
            color: color.withOpacity(0.22 + t * 0.15), borderStrokeWidth: 0),
      ]);
    }
    return CircleLayer(circles: circles);
  }

  MarkerLayer _buildHotspotMarkers() {
    return MarkerLayer(
      markers: _hotspots.asMap().entries.map((entry) {
        final idx = entry.key;
        final pos = entry.value;
        final score =
            idx < _hotspotInfos.length ? _hotspotInfos[idx].score : 0;
        final flameColor = score >= 18
            ? const Color(0xFFFF3D00)
            : score >= 13
                ? const Color(0xFFFF6B35)
                : const Color(0xFFFFB347);
        final hotspotFill = (score / 25.0).clamp(0.0, 1.0);
        return Marker(
          point: pos,
          width: 56, height: 66,
          child: GestureDetector(
            onTap: () {
              if (idx < _hotspotInfos.length) {
                showHotspotDetail(context, _hotspotInfos[idx],
                    currentPosition: _currentPosition, windDeg: _windDeg,
                    isPinned: _isPinned(_hotspotInfos[idx].position),
                    onTogglePin: () => setState(() => _togglePin('hotspot', _hotspotInfos[idx].position)));
              }
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: SizedBox(
                    width: 48, height: 5,
                    child: Stack(children: [
                      Container(color: const Color(0xFF1B5E20)),
                      FractionallySizedBox(
                        widthFactor: hotspotFill,
                        child: Container(
                          decoration: const BoxDecoration(
                            gradient: LinearGradient(colors: [Color(0xFF2E7D32), Color(0xFF66BB6A)]),
                          ),
                        ),
                      ),
                    ]),
                  ),
                ),
                const SizedBox(height: 3),
                Container(
                  width: 56, height: 56,
                  decoration: BoxDecoration(
                    color: const Color(0xFF1A1A1A),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: _isPinned(pos) ? const Color(0xFFFFD700) : flameColor,
                      width: _isPinned(pos) ? 3.5 : 3,
                    ),
                    boxShadow: [
                      BoxShadow(
                          color: (_isPinned(pos) ? const Color(0xFFFFD700) : flameColor).withOpacity(0.7),
                          blurRadius: 12,
                          spreadRadius: 2),
                    ],
                  ),
                  child: Center(
                    child: Stack(
                      alignment: Alignment.bottomCenter,
                      children: [
                        Icon(Icons.local_fire_department,
                            color: Colors.white12, size: 32),
                        ClipRect(
                          child: Align(
                            alignment: Alignment.bottomCenter,
                            heightFactor: hotspotFill.clamp(0.25, 1.0),
                            child: Icon(Icons.local_fire_department,
                                color: flameColor, size: 32),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      }).toList(),
    );
  }

  MarkerLayer _buildPinchMarkers() {
    final maxPinchScore = _pinchPoints.fold<int>(1, (m, p) => max(m, p['score'] as int? ?? 0));
    return MarkerLayer(
      markers: _pinchPoints.map((p) {
        final pos = LatLng(p['lat'] as double, p['lon'] as double);
        final pScore = p['score'] as int? ?? 0;
        final pFill = (pScore / maxPinchScore).clamp(0.0, 1.0);
        return Marker(
          point: pos,
          width: 48, height: 58,
          child: GestureDetector(
            onTap: () => showDialog(
              context: context,
              builder: (_) => StatefulBuilder(builder: (ctx, setDlgState) => AlertDialog(
                backgroundColor: const Color(0xFF2D2D2D),
                title: Row(children: [
                  const Expanded(child: Text('Affût',
                      style: TextStyle(color: Colors.white, fontSize: 15))),
                  IconButton(
                    icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                    onPressed: () => Navigator.pop(ctx),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ]),
                content: _coordsWidget(pos),
                actions: [
                  ElevatedButton.icon(
                    onPressed: () {
                      _togglePin('affut', pos);
                      setDlgState(() {});
                    },
                    icon: Icon(
                      _isPinned(pos) ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                      size: 16),
                    label: Text(_isPinned(pos) ? 'Désépingler' : 'Épingler'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFFF6B35),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.push(context, MaterialPageRoute(
                        builder: (_) => NavigationPage(
                          parcours: [_currentPosition, pos],
                          score: 0,
                          windDeg: _windDeg,
                        ),
                      ));
                    },
                    icon: const Icon(Icons.navigation, size: 16),
                    label: const Text('Naviguer'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFFF6B35),
                      foregroundColor: Colors.white,
                    ),
                  ),
                ],
              )),
            ),
            child: SizedBox(
              width: 48, height: 58,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: SizedBox(
                      width: 40, height: 5,
                      child: Stack(children: [
                        Container(color: const Color(0xFF1B5E20)),
                        FractionallySizedBox(
                          widthFactor: pFill,
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(colors: [Color(0xFF2E7D32), Color(0xFF66BB6A)]),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 3),
                  Container(
                    width: 44, height: 44,
                    decoration: BoxDecoration(
                      color: const Color(0xFF1A1A1A),
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFF4CAF50), width: 2.5),
                      boxShadow: [
                        BoxShadow(color: const Color(0xFF4CAF50).withOpacity(0.55),
                            blurRadius: 10, spreadRadius: 1),
                      ],
                    ),
                    child: const Center(
                      child: CustomPaint(
                        size: Size(26, 26),
                        painter: HuntingTowerPainter(color: Color(0xFF4CAF50)),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      }).toList(),
    );
  }

  Widget _coordsWidget(LatLng pos) {
    final lat = pos.latitude;
    final lon = pos.longitude;
    final latStr = '${lat.abs().toStringAsFixed(4)}° ${lat >= 0 ? 'N' : 'S'}';
    final lonStr = '${lon.abs().toStringAsFixed(4)}° ${lon >= 0 ? 'E' : 'O'}';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          const Icon(Icons.location_on, color: Color(0xFFFF6B35), size: 16),
          const SizedBox(width: 6),
          Text(latStr, style: const TextStyle(color: Colors.white, fontSize: 14,
              fontFamily: 'monospace')),
        ]),
        const SizedBox(height: 4),
        Row(children: [
          const SizedBox(width: 22),
          Text(lonStr, style: const TextStyle(color: Colors.white, fontSize: 14,
              fontFamily: 'monospace')),
        ]),
      ],
    );
  }

  MarkerLayer _buildMembreMarkers() {
    return MarkerLayer(
      markers: _membres.where((m) => !_chasseursMasques.contains(m.nom)).toList().asMap().entries.map((entry) {
        final i = entry.key;
        final m = entry.value;
        final inactif = m.ts == null ||
            DateTime.now().difference(m.ts!).inMinutes >= 5;
        final color = inactif ? Colors.grey : _colorForNom(m.nom);
        final initiale = m.nom.isNotEmpty ? m.nom[0].toUpperCase() : '?';
        return Marker(
          point: m.position,
          width: 70, height: inactif ? 86 : 72,
          child: Opacity(
            opacity: inactif ? 0.55 : 1.0,
            child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Tête 3D
              Container(
                width: 40, height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    center: const Alignment(-0.35, -0.4),
                    radius: 0.75,
                    colors: [
                      Color.lerp(color, Colors.white, 0.50)!,
                      color,
                      Color.lerp(color, Colors.black, 0.35)!,
                    ],
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.55),
                      blurRadius: 8,
                      offset: const Offset(2, 5),
                      spreadRadius: -2,
                    ),
                  ],
                ),
                child: Stack(
                  children: [
                    // Reflet spéculaire
                    Positioned(
                      top: 7, left: 9,
                      child: Container(
                        width: 11, height: 7,
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.38),
                          borderRadius: BorderRadius.circular(6),
                        ),
                      ),
                    ),
                    Center(
                      child: Text(initiale,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 15,
                          fontWeight: FontWeight.bold,
                          shadows: [Shadow(color: Colors.black38, blurRadius: 3)],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              // Queue
              CustomPaint(
                size: const Size(14, 10),
                painter: _PinTailPainter(color),
              ),
              // Étiquette nom
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                decoration: BoxDecoration(
                  color: Colors.black.withOpacity(0.82),
                  borderRadius: BorderRadius.circular(6),
                  border: Border.all(color: color, width: 1),
                ),
                child: Text(m.nom,
                  style: const TextStyle(color: Colors.white, fontSize: 9,
                      fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              if (inactif)
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text('hors ligne',
                    style: const TextStyle(color: Colors.grey, fontSize: 8),
                  ),
                ),
            ],
          ),
          ),
        );
      }).toList(),
    );
  }

  static const _traceColors = [
    Color(0xFF4A90E2),
    Color(0xFF7ED321),
    Color(0xFFBD10E0),
    Color(0xFF50E3C2),
    Color(0xFFE2A44A),
    Color(0xFFE24A4A),
    Color(0xFF4AE2B0),
    Color(0xFFE2E24A),
  ];

  static Color _colorForNom(String nom) {
    var hash = 0;
    for (final c in nom.codeUnits) hash = (hash * 31 + c) & 0x7FFFFFFF;
    return _traceColors[hash % _traceColors.length];
  }

  PolylineLayer _buildGroupeTracePolylines() {
    return PolylineLayer(
      polylines: _tracesGroupe.where((t) => !_chasseursMasques.contains(t['nom'])).toList().asMap().entries.map((entry) {
        final i = entry.key;
        final trace = entry.value;
        final pts = (trace['points'] as List).map((p) {
          return LatLng(
            (p['lat'] as num).toDouble(),
            (p['lon'] as num).toDouble(),
          );
        }).toList();
        final nom = trace['nom'] as String? ?? '';
        return Polyline(
          points: pts,
          color: _colorForNom(nom),
          strokeWidth: 4,
          borderColor: Colors.black38,
          borderStrokeWidth: 1,
        );
      }).toList(),
    );
  }

  MarkerLayer _buildGroupeTraceLabels() {
    final markers = <Marker>[];
    for (final entry in _tracesGroupe.asMap().entries) {
      final i = entry.key;
      final trace = entry.value;
      final nom = trace['nom'] as String;
      if (_chasseursMasques.contains(nom)) continue;
      final pts = trace['points'] as List;
      if (pts.isEmpty) continue;
      final last = pts.last;
      final pos = LatLng(
        (last['lat'] as num).toDouble(),
        (last['lon'] as num).toDouble(),
      );
      markers.add(Marker(
        point: pos,
        width: 90, height: 28,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: _colorForNom(nom),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: Colors.white, width: 1),
          ),
          child: Text(nom,
            style: const TextStyle(color: Colors.white, fontSize: 10,
                fontWeight: FontWeight.bold),
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
          ),
        ),
      ));
    }
    return MarkerLayer(markers: markers);
  }

  MarkerLayer _buildGroupeObsMarkers() {
    return MarkerLayer(
      markers: _obsGroupe.where((obs) => !_chasseursMasques.contains(obs['nom'])).map((obs) {
        final pos = LatLng(
          (obs['lat'] as num).toDouble(),
          (obs['lon'] as num).toDouble(),
        );
        final note = obs['note'] as String;
        final nom = obs['nom'] as String;
        return Marker(
          point: pos,
          width: 80, height: 72,
          child: GestureDetector(
            onTap: () => showDialog(
              context: context,
              builder: (_) => AlertDialog(
                backgroundColor: const Color(0xFF2D2D2D),
                title: Row(children: [
                  Expanded(child: Text(note,
                      style: const TextStyle(color: Colors.white, fontSize: 15))),
                  IconButton(
                    icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                    onPressed: () => Navigator.pop(context),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ]),
                content: Text('Par $nom',
                    style: const TextStyle(color: Colors.white54, fontSize: 13)),
              ),
            ),
            onLongPress: () => showDialog(
              context: context,
              builder: (_) => AlertDialog(
                backgroundColor: const Color(0xFF2D2D2D),
                title: Text(nom,
                    style: const TextStyle(color: Color(0xFF4A90E2), fontSize: 15)),
                content: Text('Masquer toutes les observations de $nom?',
                    style: const TextStyle(color: Colors.white70, fontSize: 13)),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Annuler', style: TextStyle(color: Colors.white54)),
                  ),
                  TextButton(
                    onPressed: () {
                      setState(() => _chasseursMasques.add(nom));
                      Navigator.pop(context);
                      _snack('Observations de $nom masquées');
                    },
                    child: const Text('Masquer', style: TextStyle(color: Color(0xFFFF6B35))),
                  ),
                ],
              ),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              SizedBox(
                width: 44, height: 44,
                child: Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.45), blurRadius: 6, spreadRadius: 1)],
                    ),
                    child: obsIcon(note, size: 36),
                  ),
                ),
              ),
              const SizedBox(height: 2),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: Colors.black87,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFF4A90E2), width: 1),
                ),
                child: Text(nom,
                  style: const TextStyle(color: Colors.white, fontSize: 10,
                      fontWeight: FontWeight.bold),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ]),
          ),
        );
      }).toList(),
    );
  }

  MarkerLayer _buildCurrentPositionMarker() {
    if (!_hasGpsPosition) return const MarkerLayer(markers: []);
    return MarkerLayer(markers: [
      if (_headingUp)
        Marker(
          point: _currentPosition,
          width: 120, height: 120,
          rotate: true,
          child: CustomPaint(painter: _HeadingHaloPainter()),
        ),
      Marker(
        point: _currentPosition,
        width: 32, height: 32,
        rotate: true,
        child: Transform.rotate(
          angle: _headingUp ? 0.0 : _compassHeading * pi / 180,
          child: CustomPaint(
            size: const Size(32, 32),
            painter: _PositionArrowPainter(),
          ),
        ),
      ),
    ]);
  }

  Widget _buildNorthIndicator() {
    final angle = _headingUp ? -_compassHeading * pi / 180 : 0.0;
    final bannerVisible = (!_isOnline && _showOfflineBanner) ||
        (_isOnline && _territoireCheckDone && _polygonsCache.isEmpty && _showDownloadTip);
    final windOffset = _windDeg != null ? 52.0 : 0.0;
    return Positioned(
      top: MediaQuery.of(context).padding.top + (bannerVisible ? 62 : 12) + windOffset,
      right: 16,
      child: GestureDetector(
        onTap: _toggleHeadingUp,
        child: Container(
        width: 36, height: 36,
        decoration: BoxDecoration(
          color: _headingUp
              ? const Color(0xFFFF6B35)
              : const Color(0xFF1A1A1A).withOpacity(0.88),
          shape: BoxShape.circle,
          border: Border.all(color: _headingUp ? const Color(0xFFFF6B35) : Colors.white24),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 6)],
        ),
        child: Transform.rotate(
          angle: angle,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.navigation,
                  color: _headingUp ? Colors.black : const Color(0xFFFF6B35), size: 14),
              Text('N', style: TextStyle(
                  color: _headingUp ? Colors.black : const Color(0xFFFF6B35),
                  fontSize: 8, fontWeight: FontWeight.bold, height: 1.0)),
            ],
          ),
        ),
      ),
      ),
    );
  }

  MarkerLayer _buildSalineMarkers() {
    return MarkerLayer(
      markers: () {
        final maxScore = _salines.fold<int>(1, (m, s) => max(m, s['score'] as int? ?? 0));
        return _salines.asMap().entries.map((e) {
        final idx = e.key;
        final s = e.value;
        final pos = LatLng(s['lat'] as double, s['lon'] as double);
        final score = s['score'] as int? ?? 0;
        final fillLevel = (score / maxScore).clamp(0.0, 1.0);
        final miniCubes = fillLevel >= 0.67 ? 3 : fillLevel >= 0.33 ? 2 : 1;
        return Marker(
          point: pos,
          width: 44, height: 54,
          child: TweenAnimationBuilder<double>(
            key: ValueKey('saline-$_salineGen-$idx'),
            tween: Tween(begin: 0.0, end: 1.0),
            duration: Duration(milliseconds: 250 + idx * 70),
            curve: Curves.easeOutBack,
            builder: (_, v, child) => Transform.scale(
              scale: v,
              child: Opacity(opacity: v.clamp(0.0, 1.0), child: child),
            ),
            child: GestureDetector(
            onTap: () => showDialog(
              context: context,
              builder: (_) => StatefulBuilder(builder: (ctx, setDlgState) => AlertDialog(
                backgroundColor: const Color(0xFF2D2D2D),
                title: Row(children: [
                  const Expanded(child: Text('Site de saline',
                      style: TextStyle(color: Colors.white, fontSize: 15))),
                  IconButton(
                    icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                    onPressed: () => Navigator.pop(ctx),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ]),
                content: Column(mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Emplacement idéal identifié par l\'algorithme OrignalScan pour l\'installation d\'une saline.',
                        style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.4)),
                    const SizedBox(height: 12),
                    _coordsWidget(pos),
                  ]),
                actions: [
                  ElevatedButton.icon(
                    onPressed: () {
                      _togglePin('saline', pos);
                      setDlgState(() {});
                    },
                    icon: Icon(
                      _isPinned(pos) ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                      size: 16),
                    label: Text(_isPinned(pos) ? 'Désépingler' : 'Épingler'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFFFF6B35),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.push(context, MaterialPageRoute(
                        builder: (_) => NavigationPage(
                          parcours: [_currentPosition, pos],
                          score: 0, windDeg: _windDeg,
                        ),
                      ));
                    },
                    icon: const Icon(Icons.navigation, size: 16),
                    label: const Text('Naviguer'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF37474F),
                      foregroundColor: Colors.white,
                    ),
                  ),
                ],
              )),
            ),
            child: SizedBox(
              width: 44, height: 54,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Barre de score verte
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: SizedBox(
                      width: 40, height: 5,
                      child: Stack(children: [
                        Container(color: const Color(0xFF1B5E20)),
                        FractionallySizedBox(
                          widthFactor: fillLevel,
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(colors: [Color(0xFF2E7D32), Color(0xFF66BB6A)]),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
                  const SizedBox(height: 3),
                  const SizedBox(
                    width: 44, height: 44,
                    child: CustomPaint(painter: SaltCubePainter()),
                  ),
                ],
              ),
            ),
          )),
        );
      }).toList();
      }(),
    );
  }

  MarkerLayer _buildSouilleMarkers() {
    final maxScore = _souilleSpots.fold<int>(1, (m, s) => max(m, s['score'] as int? ?? 0));
    return MarkerLayer(
      markers: _souilleSpots.asMap().entries.map((e) {
        final idx = e.key;
        final s = e.value;
        final pos = LatLng(s['lat'] as double, s['lon'] as double);
        final score = s['score'] as int? ?? 0;
        final fill = (score / 100.0).clamp(0.0, 1.0);
        final dropColor = score >= 80
            ? const Color(0xFF0097A7)
            : score >= 60
                ? const Color(0xFF29B6F6)
                : const Color(0xFF90CAF9);
        return Marker(
          point: pos,
          width: 52, height: 62,
          child: TweenAnimationBuilder<double>(
            key: ValueKey('souille-$_souilleGen-$idx'),
            tween: Tween(begin: 0.0, end: 1.0),
            duration: Duration(milliseconds: 250 + idx * 70),
            curve: Curves.easeOutBack,
            builder: (_, v, child) => Transform.scale(
              scale: v,
              child: Opacity(opacity: v.clamp(0.0, 1.0), child: child),
            ),
            child: GestureDetector(
            onTap: () => showDialog(
              context: context,
              builder: (_) => StatefulBuilder(builder: (ctx, setDlgState) => AlertDialog(
                backgroundColor: const Color(0xFF2D2D2D),
                title: Row(children: [
                  Expanded(child: Text('Souille potentielle — $score%',
                      style: const TextStyle(color: Colors.white, fontSize: 15))),
                  IconButton(
                    icon: const Icon(Icons.close, color: Color(0xFF29B6F6), size: 20),
                    onPressed: () => Navigator.pop(ctx),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                  ),
                ]),
                content: Column(mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Dépression humide identifiée par analyse combinée LiDAR TWI + données écoforestières (drainage, couvert).',
                        style: TextStyle(color: Colors.white70, fontSize: 13, height: 1.4)),
                    const SizedBox(height: 12),
                    _coordsWidget(pos),
                  ]),
                actions: [
                  ElevatedButton.icon(
                    onPressed: () {
                      _togglePin('souille', pos);
                      setDlgState(() {});
                    },
                    icon: Icon(
                      _isPinned(pos) ? Icons.push_pin_rounded : Icons.push_pin_outlined,
                      size: 16),
                    label: Text(_isPinned(pos) ? 'Désépingler' : 'Épingler'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF29B6F6),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                  ),
                  ElevatedButton.icon(
                    onPressed: () {
                      Navigator.pop(ctx);
                      Navigator.push(context, MaterialPageRoute(
                        builder: (_) => NavigationPage(
                          parcours: [_currentPosition, pos],
                          score: 0, windDeg: _windDeg,
                        ),
                      ));
                    },
                    icon: const Icon(Icons.navigation, size: 16),
                    label: const Text('Naviguer'),
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF37474F),
                      foregroundColor: Colors.white,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      textStyle: const TextStyle(fontSize: 13),
                    ),
                  ),
                ],
              )),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(2),
                  child: SizedBox(
                    width: 48, height: 5,
                    child: Stack(children: [
                      Container(color: const Color(0xFF0D2F3F)),
                      FractionallySizedBox(
                        widthFactor: fill,
                        child: Container(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(colors: [dropColor.withOpacity(0.7), dropColor]),
                          ),
                        ),
                      ),
                    ]),
                  ),
                ),
                const SizedBox(height: 3),
                Container(
                  width: 52, height: 52,
                  decoration: BoxDecoration(
                    color: const Color(0xFF1A1A1A),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: _isPinned(pos) ? const Color(0xFFFFD700) : dropColor,
                      width: _isPinned(pos) ? 3.5 : 3,
                    ),
                    boxShadow: [
                      BoxShadow(
                          color: (_isPinned(pos) ? const Color(0xFFFFD700) : dropColor).withOpacity(0.6),
                          blurRadius: 10,
                          spreadRadius: 2),
                    ],
                  ),
                  child: Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Icon(Icons.water_drop_rounded, color: dropColor.withOpacity(0.3), size: 20),
                      Text('$score%',
                        style: TextStyle(
                          color: dropColor,
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                          height: 1.0,
                        )),
                    ]),
                  ),
                ),
              ],
            ),
          ),
        ),
        );
      }).toList(),
    );
  }

  Widget _pinMarker(String type) {
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Container(
        width: 32, height: 32,
        decoration: BoxDecoration(
          color: const Color(0xFFFF6B35),
          shape: BoxShape.circle,
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 4, offset: const Offset(0, 2))],
        ),
        child: Center(
          child: Container(
            width: 18, height: 18,
            decoration: const BoxDecoration(color: Colors.black, shape: BoxShape.circle),
            padding: const EdgeInsets.all(3),
            child: type == 'affut'
                ? CustomPaint(painter: HuntingTowerPainter(color: const Color(0xFFAAAAAA)))
                : type == 'saline'
                    ? CustomPaint(painter: SaltCubePainter(color: const Color(0xFFAAAAAA)))
                    : type == 'coordonnees'
                        ? const Icon(Icons.star_rounded, color: Color(0xFFFFD700), size: 12)
                        : const Icon(Icons.local_fire_department_rounded, color: Color(0xFFAAAAAA), size: 10),
          ),
        ),
      ),
      CustomPaint(size: const Size(10, 12), painter: _PinTailPainter(const Color(0xFFFF6B35))),
    ]);
  }

  MarkerLayer _buildPinnedLayer() {
    final myMarkers = _pinnedPoints.where((p) {
      // Ne pas afficher de punaise séparée pour les hotspots déjà affichés
      if ((p['type'] as String?) == 'hotspot' && _showHotspots) {
        final pos = LatLng(p['lat'] as double, p['lon'] as double);
        return !_hotspots.any((h) =>
            h.latitude.toStringAsFixed(5) == pos.latitude.toStringAsFixed(5) &&
            h.longitude.toStringAsFixed(5) == pos.longitude.toStringAsFixed(5));
      }
      return true;
    }).map((p) {
      final pos = LatLng(p['lat'] as double, p['lon'] as double);
      final type = p['type'] as String? ?? 'hotspot';
      return Marker(
        point: pos,
        width: 36, height: 44,
        child: GestureDetector(
          onTap: () => showDialog(
            context: context,
            builder: (_) => AlertDialog(
              backgroundColor: const Color(0xFF2D2D2D),
              title: Row(children: [
                Expanded(child: Text(
                    (p['nom'] as String?)?.isNotEmpty == true ? p['nom'] as String : 'Point épinglé',
                    style: const TextStyle(color: Colors.white, fontSize: 15))),
                IconButton(
                  icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                  onPressed: () => Navigator.pop(context),
                  padding: EdgeInsets.zero, constraints: const BoxConstraints(),
                ),
              ]),
              content: _coordsWidget(pos),
              actions: [
                TextButton.icon(
                  onPressed: () { Navigator.pop(context); _togglePin(type, pos); },
                  icon: const Icon(Icons.push_pin_outlined, size: 16, color: Color(0xFFFFD700)),
                  label: const Text('Désépingler', style: TextStyle(color: Color(0xFFFFD700))),
                ),
                ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    Navigator.push(context, MaterialPageRoute(
                      builder: (_) => NavigationPage(parcours: [_currentPosition, pos], score: 0, windDeg: _windDeg),
                    ));
                  },
                  icon: const Icon(Icons.navigation, size: 16),
                  label: const Text('Naviguer'),
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFFF6B35), foregroundColor: Colors.white),
                ),
              ],
            ),
          ),
          child: _pinMarker(type),
        ),
      );
    });

    final groupeMarkers = _groupePins.where((p) => !_chasseursMasques.contains(p['nom'])).map((p) {
      final pos = LatLng(p['lat'] as double, p['lon'] as double);
      final type = p['type'] as String? ?? 'hotspot';
      final nom = p['nom'] as String? ?? '?';
      return Marker(
        point: pos,
        width: 44, height: 56,
        child: GestureDetector(
          onTap: () => showDialog(
            context: context,
            builder: (_) => AlertDialog(
              backgroundColor: const Color(0xFF2D2D2D),
              title: Row(children: [
                Expanded(child: Text('Épinglé par $nom',
                    style: const TextStyle(color: Colors.white, fontSize: 14))),
                IconButton(
                  icon: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 20),
                  onPressed: () => Navigator.pop(context),
                  padding: EdgeInsets.zero, constraints: const BoxConstraints(),
                ),
              ]),
              content: _coordsWidget(pos),
              actions: [
                ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pop(context);
                    Navigator.push(context, MaterialPageRoute(
                      builder: (_) => NavigationPage(parcours: [_currentPosition, pos], score: 0, windDeg: _windDeg),
                    ));
                  },
                  icon: const Icon(Icons.navigation, size: 16),
                  label: const Text('Naviguer'),
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFFF6B35), foregroundColor: Colors.white),
                ),
              ],
            ),
          ),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(nom, style: const TextStyle(color: Colors.white, fontSize: 9,
                fontWeight: FontWeight.bold, shadows: [Shadow(color: Colors.black, blurRadius: 3)])),
            const SizedBox(height: 1),
            _pinMarker(type),
          ]),
        ),
      );
    });

    return MarkerLayer(markers: [...myMarkers, if (_groupeObsVisible) ...groupeMarkers]);
  }

  Widget _buildSelectedLotPanel() {
    final idx = _selectedCadastreLot!;
    final noLot = idx < _cadastreNoLots.length && _cadastreNoLots[idx].isNotEmpty
        ? _cadastreNoLots[idx]
        : 'Lot sélectionné';
    return Positioned(
      bottom: 140, left: 16,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 240),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A).withOpacity(0.95),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFFF6B35).withOpacity(0.5)),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 10)],
        ),
        child: Row(children: [
          const Icon(Icons.fence_rounded, color: Color(0xFFFF6B35), size: 18),
          const SizedBox(width: 8),
          Expanded(
            child: Text(noLot,
                style: const TextStyle(color: Colors.white, fontSize: 13,
                    fontWeight: FontWeight.bold),
                overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: 8),
          SizedBox(
            height: 32,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF2D5016),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: _downloadingLotTerritoire ? null : (_downloadedLotNoms.contains('Lot $noLot')
                  ? () => setState(() => _selectedCadastreLot = null)
                  : _downloadLotTerritoire),
              child: _downloadingLotTerritoire
                  ? const SizedBox(width: 14, height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                  : Text(
                      _downloadedLotNoms.contains('Lot $noLot') ? 'Retour sur la carte' : 'Carte éco',
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
            ),
          ),
          const SizedBox(width: 4),
          GestureDetector(
            onTap: () => setState(() => _selectedCadastreLot = null),
            child: const Icon(Icons.close, color: Color(0xFFFF6B35), size: 18),
          ),
        ]),
      ),
    );
  }

  Future<void> _downloadCurrentZone() async {
    if (_downloadingZone) return;
    setState(() => _showLayerPanel = false);

    // Définition des couches téléchargeables
    final allSources = [
      {'label': 'Carte écoforestière', 'key': 'eco', 'icon': '🌿'},
      {'label': 'Satellite ESRI', 'key': 'esri', 'icon': '🛰️'},
      {'label': 'Satellite Mapbox', 'key': 'mapbox', 'icon': '🛰️'},
      {'label': 'Relief topographique', 'key': 'topo', 'icon': '⛰️'},
      {'label': 'LiDAR souilles', 'key': 'lidar', 'icon': '💧'},
    ];
    final selected = {for (final s in allSources) s['key']!: true};
    final nomCtrl = TextEditingController();

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setS) => AlertDialog(
          backgroundColor: const Color(0xFF2A2A2A),
          title: const Text('Télécharger ma zone', style: TextStyle(color: Colors.white)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: nomCtrl,
              autofocus: true,
              style: const TextStyle(color: Colors.white),
              decoration: const InputDecoration(
                hintText: 'Nom de la zone (ex: Lac Pikauba)',
                hintStyle: TextStyle(color: Colors.white38),
                enabledBorder: UnderlineInputBorder(borderSide: BorderSide(color: Colors.white38)),
                focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: Color(0xFFFF6B35))),
              ),
            ),
            const SizedBox(height: 14),
            const Align(alignment: Alignment.centerLeft,
              child: Text('Couches à télécharger :',
                  style: TextStyle(color: Colors.white54, fontSize: 12))),
            const SizedBox(height: 6),
            for (final src in allSources)
              InkWell(
                onTap: () => setS(() => selected[src['key']!] = !(selected[src['key']!]!)),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 5),
                  child: Row(children: [
                    Icon(selected[src['key']!]! ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                        color: selected[src['key']!]! ? const Color(0xFFFF6B35) : Colors.white38, size: 20),
                    const SizedBox(width: 10),
                    Text('${src['icon']}  ${src['label']}',
                        style: TextStyle(color: selected[src['key']!]! ? Colors.white : Colors.white54, fontSize: 13)),
                  ]),
                ),
              ),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Annuler', style: TextStyle(color: Colors.white54))),
            TextButton(
              onPressed: () {
                final v = nomCtrl.text.trim();
                if (v.isNotEmpty) Navigator.pop(ctx, {'nom': v, 'selected': Map<String, bool>.from(selected)});
              },
              child: const Text('Télécharger', style: TextStyle(color: Color(0xFFFF6B35))),
            ),
          ],
        ),
      ),
    );
    if (result == null) return;
    final nom = result['nom'] as String;
    final sel = result['selected'] as Map<String, bool>;

    final bounds = _mapController.camera.visibleBounds;
    final minLat = bounds.south; final maxLat = bounds.north;
    final minLon = bounds.west;  final maxLon = bounds.east;

    setState(() { _downloadingZone = true; _zoneStatus = 'Démarrage…'; _zoneProgress = null; });

    // Sources de tuiles selon sélection
    final tileSources = <Map<String, String>>[
      if (sel['esri'] == true) {'label': 'Satellite ESRI', 'url': 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}'},
      if (sel['mapbox'] == true) {'label': 'Satellite Mapbox', 'url': 'https://api.mapbox.com/styles/v1/mapbox/satellite-v9/tiles/{z}/{x}/{y}?access_token=$_mapboxToken'},
      if (sel['topo'] == true) {'label': 'Relief topographique', 'url': 'https://tile.opentopomap.org/{z}/{x}/{y}.png'},
    ];
    final lidarSources = <Map<String, String>>[
      if (sel['lidar'] == true) {'label': 'LiDAR TWI', 'url': _lidarTwiUrl},
    ];

    try {
      // 1. Carte écoforestière (polygones GeoJSON)
      if (sel['eco'] == true) {
        setState(() => _zoneStatus = 'Carte éco…');
        final ecoCount = TerritoireService.estimateTileCount(minLat, minLon, maxLat, maxLon);
        if (ecoCount <= 4) {
          await TerritoireService.downloadTerritoire(
            nom: nom,
            minLat: minLat, minLon: minLon,
            maxLat: maxLat, maxLon: maxLon,
            onStatus: (s) { if (mounted) setState(() => _zoneStatus = 'Éco · $s'); },
          );
        }
      }

      // 2. Toutes les couches de tuiles
      final satCount = SatelliteCacheService.estimateTileCount(minLat, minLon, maxLat, maxLon);
      if (satCount <= 3000) {
        for (int i = 0; i < tileSources.length; i++) {
          final src = tileSources[i];
          if (mounted) setState(() { _zoneProgress = 0; _zoneStatus = '${src['label']} (${i + 1}/${tileSources.length})…'; });
          try {
            await SatelliteCacheService.downloadTiles(
              urlTemplate: src['url']!,
              minLat: minLat, minLon: minLon,
              maxLat: maxLat, maxLon: maxLon,
              onProgress: (done, total, s) {
                if (mounted) setState(() {
                  _zoneProgress = total > 0 ? done / total : null;
                  _zoneStatus = '${src['label']} · $s';
                });
              },
            );
          } catch (_) {}
        }
      }

      // 3. Tuiles LiDAR (WMS EPSG:4326)
      if (lidarSources.isNotEmpty) {
        final lidarCount = SatelliteCacheService.estimateWmsTileCount4326(
            minLat, minLon, maxLat, maxLon);
        if (lidarCount <= 5000) {
          for (int i = 0; i < lidarSources.length; i++) {
            final src = lidarSources[i];
            if (mounted) setState(() { _zoneProgress = 0; _zoneStatus = '${src['label']} (${i + 1}/${lidarSources.length})…'; });
            try {
              await SatelliteCacheService.downloadWmsTiles4326(
                urlTemplate: src['url']!,
                minLat: minLat, minLon: minLon,
                maxLat: maxLat, maxLon: maxLon,
                onProgress: (done, total, s) {
                  if (mounted) setState(() {
                    _zoneProgress = total > 0 ? done / total : null;
                    _zoneStatus = '${src['label']} · $s';
                  });
                },
              );
            } catch (_) {}
          }
        }
      }

      await TerritoireService.setActiveTerritoire(nom);
      await _reloadTerritoire();

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('« $nom » téléchargé pour hors réseau !', style: const TextStyle(color: Colors.white)),
          backgroundColor: const Color(0xFF1C1C1C),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: const Color(0xFF4CAF50).withOpacity(0.5)),
          ),
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 28),
          duration: const Duration(seconds: 5),
        ));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Erreur : $e', style: const TextStyle(color: Colors.white)),
          backgroundColor: const Color(0xFF1C1C1C),
          behavior: SnackBarBehavior.floating,
          margin: const EdgeInsets.fromLTRB(16, 0, 16, 28),
        ));
      }
    } finally {
      if (mounted) setState(() { _downloadingZone = false; _zoneStatus = ''; _zoneProgress = null; });
    }
  }

  Widget _buildLayerPanel() {
    final maxH = MediaQuery.of(context).size.height - 120 - MediaQuery.of(context).padding.top - 80;
    return Positioned(
      bottom: 120, right: 12,
      child: Container(
        width: 250,
        constraints: BoxConstraints(maxHeight: maxH),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A).withOpacity(0.97),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white24),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 10)],
        ),
        child: SingleChildScrollView(
          child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [

            // ══ FOND DE CARTE ══
            _panelHeader('Fond de carte'),
            _layerRadio('Carte', Icons.map_rounded, !_satellite,
                () => setState(() { _satellite = false; })),
            _layerRadio('Satellite', Icons.satellite_alt_rounded, _satellite && _satSource != 'topo',
                () => setState(() { _satellite = true; if (_satSource == 'topo') _satSource = 'esri'; if (_ecoOpacity > 0.5) _ecoOpacity = 0.4; })),
            if (_satellite && _satSource != 'topo')
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Wrap(spacing: 6, runSpacing: 6, children: [
                  _satChip('ESRI', 'esri'),
                  _satChip('Sentinel', 'sentinel'),
                  _satChip('MRNF QC', 'mern'),
                ]),
              ),
            _layerRadio('Topographique', Icons.terrain_rounded, _satellite && _satSource == 'topo',
                () => setState(() { _satellite = true; _satSource = 'topo'; })),

            // ══ SUPERPOSITIONS ══
            const Divider(color: Colors.white12, height: 1),
            _panelHeader('Superpositions'),
            _overlayRow(
              icon: Icons.forest_rounded,
              label: 'Carte éco',
              active: _ecoOpacity > 0,
              color: const Color(0xFFFF6B35),
              opacity: _ecoOpacity,
              onToggle: () {
                setState(() => _showLayerPanel = false);
                Navigator.push(context, MaterialPageRoute(
                  builder: (_) => TerritoireDownloadPage(
                    initialCenter: _mapController.camera.center,
                    initialZoom: _mapController.camera.zoom,
                    satUrlTemplate: null,
                    satSource: null,
                    mapboxToken: _mapboxToken,
                    ecoOnly: true,
                  ),
                )).then((_) => _reloadTerritoire());
              },
              onSlider: (v) => setState(() => _ecoOpacity = v),
            ),
            _layerToggle('Codes de peuplements', Icons.label_rounded,
                _showPolygonLabels, () {
                  setState(() { _showPolygonLabels = !_showPolygonLabels; });
                }),
            _layerToggle('Terres privées', Icons.fence_rounded,
                _showTerresPrivees, () {
                  if (!_showTerresPrivees && !_requirePremium()) return;
                  final enabling = !_showTerresPrivees;
                  setState(() { _showTerresPrivees = !_showTerresPrivees; _showLayerPanel = false; });
                  if (enabling) _fetchCadastre();
                }),
            const Divider(color: Colors.white12, height: 1),
            _panelHeader('LiDAR'),
            _overlayRow(
              icon: Icons.water_drop_rounded,
              label: 'Indice d\'humidité (LiDAR)',
              active: _showTWI,
              color: const Color(0xFF29B6F6),
              opacity: _twiOpacity,
              onToggle: () {
                if (!_showTWI && !_requirePremium()) return;
                setState(() { _showTWI = !_showTWI; _showLayerPanel = false; });
              },
              onSlider: (v) => setState(() => _twiOpacity = v),
            ),
            _layerToggle(
              'Chemins forestiers', Icons.route_rounded,
              _showRoads, () {
                if (_roadsLoading) return;
                if (!_showRoads && _roadPolylines.isEmpty) {
                  _loadRoads();
                } else {
                  setState(() { _showRoads = !_showRoads; _showLayerPanel = false; });
                }
              },
              trailing: _roadsLoading
                  ? const SizedBox(
                      width: 14, height: 14,
                      child: CircularProgressIndicator(strokeWidth: 1.5, color: Colors.white38))
                  : null,
            ),
            for (final pdfLayer in _pdfLayers) ...[
              _overlayRow(
                icon: Icons.picture_as_pdf_rounded,
                label: pdfLayer.name,
                active: pdfLayer.visible,
                color: const Color(0xFFFF6B35),
                opacity: pdfLayer.opacity,
                onToggle: () => setState(() => pdfLayer.visible = !pdfLayer.visible),
                onSlider: (v) { setState(() => pdfLayer.opacity = v); _savePdfLayers(); },
                trailing: GestureDetector(
                  onTap: () { setState(() => _pdfLayers.removeWhere((l) => l.id == pdfLayer.id)); File(pdfLayer.imagePath).deleteSync(); _savePdfLayers(); },
                  child: const Icon(Icons.close, color: Colors.white24, size: 16),
                ),
              ),
            ],
            InkWell(
              onTap: () { setState(() => _showLayerPanel = false); _importPdf(); },
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                child: Row(children: [
                  const Icon(Icons.add_rounded, color: Colors.white38, size: 16),
                  const SizedBox(width: 8),
                  const Text('Importer carte GeoPDF', style: TextStyle(color: Colors.white54, fontSize: 12)),
                ]),
              ),
            ),

            const SizedBox(height: 4),
          ],
        ),
        ),
      ),
    );
  }

  String _currentSatUrl() {
    if (!_satellite) return '';
    return _satSource == 'mern'
        ? 'https://servicesmatriciels.mern.gouv.qc.ca/erdas-iws/ogc/wmts/Imagerie_Continue?layer=Imagerie_GQ&style=default&tilematrixset=GoogleMapsCompatibleExt2:epsg:3857&Service=WMTS&Request=GetTile&Version=1.0.0&Format=image/jpeg&TileMatrix={z}&TileCol={x}&TileRow={y}'
        : _satSource == 'esri'
            ? 'https://server.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/{z}/{y}/{x}'
            : _satSource == 'sentinel'
                ? 'https://tiles.maps.eox.at/wmts/1.0.0/s2cloudless-2023_3857/default/g/{z}/{y}/{x}.jpg'
                : _satSource == 'topo'
                    ? 'https://tile.opentopomap.org/{z}/{x}/{y}.png'
                    : 'https://api.mapbox.com/styles/v1/mapbox/satellite-v9/tiles/{z}/{x}/{y}?access_token=$_mapboxToken';
  }

  Widget _panelHeader(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 10, 14, 4),
    child: Text(label, style: const TextStyle(color: Colors.white54, fontSize: 10,
        fontWeight: FontWeight.w700, letterSpacing: 1.0)),
  );

  Widget _satChip(String label, String source) {
    final active = _satSource == source;
    return GestureDetector(
      onTap: () => setState(() { _satSource = source; _mernTileErrors = 0; }),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: active ? const Color(0xFF4A90E2) : const Color(0xFF2A2A2A),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: active ? const Color(0xFF4A90E2) : Colors.white24),
        ),
        child: Text(label, style: TextStyle(
            color: active ? Colors.white : Colors.white54,
            fontSize: 11, fontWeight: active ? FontWeight.w600 : FontWeight.normal)),
      ),
    );
  }

  Widget _overlayRow({
    required IconData icon,
    required String label,
    required bool active,
    required Color color,
    required double opacity,
    required VoidCallback onToggle,
    required ValueChanged<double> onSlider,
    Widget? trailing,
  }) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      InkWell(
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Row(children: [
            Icon(icon, color: active ? color : Colors.white38, size: 17),
            const SizedBox(width: 10),
            Expanded(child: Text(label,
                style: TextStyle(color: active ? Colors.white : Colors.white54, fontSize: 13),
                maxLines: 1, overflow: TextOverflow.ellipsis)),
            if (trailing != null) ...[const SizedBox(width: 4), trailing]
            else if (active) Text('${(opacity * 100).round()}%',
                style: const TextStyle(color: Colors.white38, fontSize: 11)),
          ]),
        ),
      ),
      if (active)
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 14, 2),
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              activeTrackColor: color,
              thumbColor: color,
              inactiveTrackColor: Colors.white12,
              trackHeight: 2,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
            ),
            child: Slider(value: opacity, min: 0.05, max: 1.0, onChanged: onSlider),
          ),
        ),
    ]);
  }

  Widget _layerRadio(String label, IconData icon, bool selected, VoidCallback onTap, {String? subtitle}) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(children: [
          Icon(icon, color: selected ? const Color(0xFFFF6B35) : Colors.white54, size: 18),
          const SizedBox(width: 10),
          Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(label, style: TextStyle(color: selected ? Colors.white : Colors.white60, fontSize: 13)),
              if (subtitle != null)
                Text(subtitle, style: const TextStyle(color: Colors.white38, fontSize: 10)),
            ],
          )),
          Icon(selected ? Icons.radio_button_checked : Icons.radio_button_off,
              color: selected ? const Color(0xFFFF6B35) : Colors.white24, size: 18),
        ]),
      ),
    );
  }

  Widget _layerToggle(String label, IconData icon, bool active, VoidCallback onTap, {Widget? trailing}) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        child: Row(children: [
          Icon(icon, color: active ? const Color(0xFFFF6B35) : Colors.white54, size: 18),
          const SizedBox(width: 10),
          Expanded(child: Text(label,
              style: TextStyle(color: active ? Colors.white : Colors.white60, fontSize: 13))),
          if (trailing != null) ...[trailing, const SizedBox(width: 6)],
          Icon(active ? Icons.check_box : Icons.check_box_outline_blank,
              color: active ? const Color(0xFFFF6B35) : Colors.white24, size: 18),
        ]),
      ),
    );
  }

  String _windCardinal(double deg) {
    const dirs = ['N', 'NE', 'E', 'SE', 'S', 'SO', 'O', 'NO'];
    return dirs[((deg + 22.5) / 45).floor() % 8];
  }

  Widget _buildWindIndicator() {
    final deg = _windDeg!;
    final speed = _windSpeed ?? 0.0;
    final bannerVisible = (!_isOnline && _showOfflineBanner) ||
        (_isOnline && _territoireCheckDone && _polygonsCache.isEmpty && _showDownloadTip);
    return Positioned(
      top: MediaQuery.of(context).padding.top + (bannerVisible ? 62 : 12),
      right: 16,
      child: GestureDetector(
        onTap: (_isOnline || _windDeg != null) ? () => Navigator.push(context, MaterialPageRoute(
          builder: (_) => MeteoPage(
            latitude: _currentPosition.latitude,
            longitude: _currentPosition.longitude,
            windDeg: _windDeg,
            windSpeed: _windSpeed,
            windCached: _windCached,
          ),
        )) : () => _snack('Météo non disponible hors ligne', error: true),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: const Color(0xFF1A1A1A).withOpacity(0.88),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: Colors.white24),
            boxShadow: [
              BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 6)
            ],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Transform.rotate(
                angle: (deg + 180) * pi / 180,
                child: const Icon(Icons.navigation,
                    color: Colors.white70, size: 15),
              ),
              const SizedBox(width: 6),
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('${speed.round()} km/h',
                      style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                          fontWeight: FontWeight.w500)),
                  Text(_windCardinal(deg),
                      style: const TextStyle(
                          color: Colors.white38,
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 0.5)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }


  Widget _buildOfflineBanner() {
    final hasData = _polygonsCache.isNotEmpty;
    return Positioned(
      top: MediaQuery.of(context).padding.top + 8,
      left: 16, right: 16,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: hasData
              ? const Color(0xFF8B4513).withOpacity(0.95)
              : const Color(0xFFB71C1C).withOpacity(0.95),
          borderRadius: BorderRadius.circular(12),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.4), blurRadius: 6)],
        ),
        child: Row(
          children: [
            GestureDetector(
              onTap: () => setState(() => _showOfflineBanner = false),
              child: const Icon(Icons.close, color: Colors.white54, size: 16),
            ),
            const SizedBox(width: 8),
            Icon(hasData ? Icons.wifi_off : Icons.warning_amber_rounded,
                color: Colors.white, size: 16),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                hasData
                    ? 'Hors ligne — GPS, carte et algorithmes disponibles'
                    : 'Hors ligne sans carte — télécharge la carte éco avant de partir en chasse pour utiliser les algorithmes',
                style: const TextStyle(color: Colors.white, fontSize: 11),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDownloadTip() {
    return Positioned(
      bottom: 110,
      left: 16, right: 16,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        decoration: BoxDecoration(
          gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF0C2610), Color(0xFF163520)],
          ),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: const Color(0xFF66BB6A).withOpacity(0.5), width: 1.5),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.6), blurRadius: 18, offset: const Offset(0, 6))],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('🫎', style: TextStyle(fontSize: 26)),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Ton territoire t\'attend !',
                      style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800, height: 1.2),
                    ),
                    SizedBox(height: 3),
                    Text(
                      'Spots, salines, habitats — hors réseau',
                      style: TextStyle(color: Color(0xFF81C784), fontSize: 11, fontWeight: FontWeight.w500),
                    ),
                  ],
                ),
              ),
              GestureDetector(
                onTap: () => setState(() => _showDownloadTip = false),
                child: const Padding(
                  padding: EdgeInsets.only(left: 4),
                  child: Icon(Icons.close, color: Colors.white30, size: 18),
                ),
              ),
            ]),
            const SizedBox(height: 10),
            const Text(
              'Télécharge ta carte éco une fois → trouve les meilleurs habitats, analyse le couvert forestier et trace tes parcours même au fond du bois.',
              style: TextStyle(color: Colors.white54, fontSize: 12, height: 1.45),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () {
                  setState(() => _showDownloadTip = false);
                  Navigator.push(context, MaterialPageRoute(
                    builder: (_) => TerritoireDownloadPage(
                      initialCenter: _mapController.camera.center,
                      initialZoom: _mapController.camera.zoom,
                      satUrlTemplate: null,
                      satSource: null,
                      mapboxToken: _mapboxToken,
                      ecoOnly: true,
                    ),
                  )).then((_) => _reloadTerritoire());
                },
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF43A047),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 11),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                  elevation: 0,
                ),
                child: const Text('🗺️  Préparer mon territoire', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCrosshair() {
    if (!_showActionPanel) return const SizedBox.shrink();
    return Positioned.fill(
      child: IgnorePointer(
        child: Center(
          child: CustomPaint(
              size: const Size(48, 48), painter: CrosshairPainter()),
        ),
      ),
    );
  }

  Widget _buildStatusBarOverlay() {
    return Positioned(
      top: 0, left: 0, right: 0,
      child: Container(
        height: MediaQuery.of(context).padding.top + 6,
        color: Colors.black.withOpacity(0.45),
      ),
    );
  }

  Widget _buildParcoursBanner() {
    return Positioned(
      top: MediaQuery.of(context).padding.top + 10, left: 16, right: 110,
      child: Container(
        padding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: const Color(0xFF1A1A1A).withOpacity(0.95),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
              color: const Color(0xFFFF6B35).withOpacity(0.3)),
          boxShadow: [
            BoxShadow(
                color: Colors.black.withOpacity(0.5), blurRadius: 10)
          ],
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          if (_parcoursBlocked)
            const Row(children: [
              Icon(Icons.block, color: Color(0xFFFF6B35), size: 16),
              SizedBox(width: 6),
              Text('Parcours bloqué',
                  style: TextStyle(color: Color(0xFFFF6B35),
                      fontWeight: FontWeight.bold, fontSize: 13)),
            ])
          else ...[
          GestureDetector(
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => NavigationPage(
                  parcours: _parcours,
                  score: _parcoursScore,
                  windDeg: _windDeg,
                ),
              ),
            ),
            child: const Row(children: [
              Icon(Icons.navigation,
                  color: Color(0xFF2D5016), size: 20),
              SizedBox(width: 4),
              Text('Naviguer',
                  style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.bold,
                      fontSize: 13)),
            ]),
          ),
          const SizedBox(width: 10),
          GestureDetector(
            onTap: _saveParcours,
            child: Icon(
              _activeSavedParcoursId != null ? Icons.bookmark : Icons.bookmark_border,
              color: _activeSavedParcoursId != null ? const Color(0xFFFFD700) : Colors.white70,
              size: 20,
            ),
          ),
          ],
          const SizedBox(width: 10),
          GestureDetector(
            onTap: () => setState(() { _showParcours = false; _parcoursBlocked = false; _activeSavedParcoursId = null; }),
            child: const Icon(Icons.close,
                color: Color(0xFFFF6B35), size: 20),
          ),
        ]),
      ),
    );
  }

  // ── Panel gauche — actions ───────────────────────────────────────────────
  Widget _buildActionPanel() {
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeInOut,
      left: _showActionPanel ? 0 : -70,
      top: 0, bottom: 0,
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 70,
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.85),
              decoration: BoxDecoration(
                color: const Color(0xFF1A1A1A).withOpacity(0.94),
                border: Border(
                  top: BorderSide(
                      color: const Color(0xFFFF6B35).withOpacity(0.3)),
                  bottom: BorderSide(
                      color: const Color(0xFFFF6B35).withOpacity(0.3)),
                ),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black.withOpacity(0.5),
                      blurRadius: 12,
                      offset: const Offset(4, 0))
                ],
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                    vertical: 10, horizontal: 8),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    mapActionBtn(
                      icon: Icons.push_pin_rounded,
                      label: 'Obs.',
                      color: const Color(0xFFFF6B35),
                      active: false,
                      onTap: _addObservation,
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: (_mesObsVisible && _groupeObsVisible && _monTraceVisible && _tracesGroupeVisible)
                          ? Icons.visibility_rounded
                          : Icons.visibility_off_rounded,
                      label: 'Visibilité',
                      color: const Color(0xFFFF6B35),
                      active: !(_mesObsVisible && _groupeObsVisible && _monTraceVisible && _tracesGroupeVisible),
                      onTap: _ouvrirMenuMasquage,
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.local_fire_department,
                      label: 'Hot',
                      color: const Color(0xFFFF6B35),
                      active: _showHotspots,
                      onTap: _toggleHotspots,
                      onLongPress: _showHotspots
                          ? () => _toggleHotspots(forceRefresh: true)
                          : null,
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.cabin,
                      label: 'Affût',
                      color: const Color(0xFFFF6B35),
                      active: _showPinchPoints,
                      loading: _loadingPinch,
                      onTap: _togglePinchPoints,
                      customIcon: const SizedBox(
                        width: 22, height: 22,
                        child: CustomPaint(
                            painter: HuntingTowerPainter(color: Color(0xFFFF6B35))),
                      ),
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.view_in_ar,
                      label: 'Saline',
                      color: const Color(0xFFFF6B35),
                      active: _showSalines,
                      loading: _loadingSalines,
                      onTap: _toggleSalines,
                      customIcon: const CustomPaint(
                        size: Size(26, 26),
                        painter: SaltCubePainter(),
                      ),
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.water_drop_rounded,
                      label: 'Souille',
                      color: const Color(0xFF29B6F6),
                      active: _showSouilles,
                      loading: _loadingSouilles,
                      onTap: _toggleSouilles,
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.route_rounded,
                      label: 'Parcours',
                      color: const Color(0xFFFF6B35),
                      active: _showParcours,
                      loading: _loadingParcours,
                      onTap: _showParcours
                          ? () => setState(() => _showParcours = false)
                          : _showParcoursDialog,
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.fiber_manual_record,
                      label: 'Suivi',
                      color: const Color(0xFFFF6B35),
                      active: _recording,
                      onTap: _toggleRecording,
                      customIcon: Icon(
                        _recording ? Icons.stop_rounded : Icons.fiber_manual_record,
                        color: const Color(0xFFFF6B35),
                        size: 22,
                      ),
                    ),
                    const SizedBox(height: 6),
                    mapActionBtn(
                      icon: Icons.list_alt_rounded,
                      label: 'Registre',
                      color: const Color(0xFF4A90E2),
                      active: false,
                      onTap: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute(
                            builder: (_) => SuivisPage(
                              tracks: List.unmodifiable(_savedTracks),
                              onRename: _renameTrack,
                              onDelete: _deleteTrack,
                              onCenterMap: (idx) {
                                _centerOnTrack(idx);
                              },
                              savedParcours: List.unmodifiable(_savedParcoursList),
                              onLoadParcours: _loadSavedParcoursOnMap,
                              onDeleteParcours: _deleteSavedParcours,
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ),
            ),
            GestureDetector(
              onTap: () =>
                  setState(() => _showActionPanel = !_showActionPanel),
              child: Container(
                width: 28, height: 64,
                decoration: BoxDecoration(
                  color: const Color(0xFF2D2D2D).withOpacity(0.92),
                  borderRadius: const BorderRadius.horizontal(
                      right: Radius.circular(12)),
                  border: Border(
                    right: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                    top: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                    bottom: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                  ),
                  boxShadow: [
                    BoxShadow(
                        color: Colors.black.withOpacity(0.4),
                        blurRadius: 8,
                        offset: const Offset(2, 0))
                  ],
                ),
                child: Icon(
                  _showActionPanel
                      ? Icons.chevron_left
                      : Icons.chevron_right,
                  color: const Color(0xFFFF6B35),
                  size: 16,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Panel droit — navigation ─────────────────────────────────────────────
  Widget _buildNavPanel() {
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeInOut,
      right: _showNavPanel ? 0 : -70,
      top: 0, bottom: 0,
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            GestureDetector(
              onTap: () =>
                  setState(() => _showNavPanel = !_showNavPanel),
              child: Container(
                width: 28, height: 64,
                decoration: BoxDecoration(
                  color: const Color(0xFF2D2D2D).withOpacity(0.92),
                  borderRadius: const BorderRadius.horizontal(
                      left: Radius.circular(12)),
                  border: Border(
                    left: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                    top: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                    bottom: BorderSide(
                        color: const Color(0xFFFF6B35).withOpacity(0.4)),
                  ),
                  boxShadow: [
                    BoxShadow(
                        color: Colors.black.withOpacity(0.4),
                        blurRadius: 8,
                        offset: const Offset(-2, 0))
                  ],
                ),
                child: Icon(
                  _showNavPanel
                      ? Icons.chevron_right
                      : Icons.chevron_left,
                  color: const Color(0xFFFF6B35),
                  size: 16,
                ),
              ),
            ),
            Container(
              width: 70,
              constraints: BoxConstraints(
                  maxHeight: MediaQuery.of(context).size.height * 0.75),
              decoration: const BoxDecoration(
                color: Color(0xFF1A1A1A),
                border: Border(
                  top: BorderSide(color: Colors.white12),
                  bottom: BorderSide(color: Colors.white12),
                ),
                boxShadow: [
                  BoxShadow(
                      color: Colors.black54,
                      blurRadius: 12,
                      offset: Offset(-4, 0))
                ],
              ),
              child: SingleChildScrollView(
                padding: EdgeInsets.fromLTRB(
                    8,
                    _windDeg != null ? MediaQuery.of(context).padding.top + 60 : 14,
                    8,
                    14),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (!PremiumService.isPremium) ...[
                      _navBtn(Icons.workspace_premium_rounded, 'Pro',
                          () => showDialog(
                                context: context,
                                builder: (_) => const PremiumPopup(),
                              ),
                          color: const Color(0xFFFF6B35)),
                      const SizedBox(height: 10),
                    ],
                    _navBtn(Icons.wb_sunny_rounded, 'Météo',
                        (_isOnline || _windDeg != null) ? () => Navigator.push(context, MaterialPageRoute(
                          builder: (_) => MeteoPage(
                            latitude: _currentPosition.latitude,
                            longitude: _currentPosition.longitude,
                            windDeg: _windDeg,
                            windSpeed: _windSpeed,
                            windCached: _windCached,
                          ),
                        )) : () => _snack('Météo non disponible hors ligne', error: true),
                        color: (_isOnline || _windDeg != null) ? const Color(0xFFBDBDBD) : Colors.white24),
                    const SizedBox(height: 10),
                    _navBtn(Icons.people, 'Groupe',
                        _isOnline
                            ? _sharePosition
                            : () => _snack('Groupe non disponible hors ligne', error: true),
                        color: _isOnline
                            ? (_groupeActif ? const Color(0xFFFF6B35) : const Color(0xFFBDBDBD))
                            : Colors.white24,
                        badgeColor: _groupeActif
                            ? (_unreadMessages > 0
                                ? Colors.red
                                : (_membres.any((m) => m.nom != _monNom)
                                    ? const Color(0xFF4CAF50)
                                    : const Color(0xFFFF6B35)))
                            : null,
                        badgeCount: _unreadMessages),
                    const SizedBox(height: 10),
                    _navBtn(Icons.info_outline_rounded, 'À propos',
                        () => Navigator.push(context, MaterialPageRoute(
                              builder: (_) => const AboutPage(),
                            )).then((_) {
                          if (!mounted) return;
                          if (CoachMarkOverlay.pendingShow && !_showCoach) {
                            CoachMarkOverlay.pendingShow = false;
                            setState(() {
                              _showCoach = true;
                              _showActionPanel = true;
                              _showNavPanel = true;
                            });
                          }
                        })),
                    const SizedBox(height: 10),
                    _navBtn(Icons.help_outline_rounded, 'Aide',
                        () => Navigator.push(context,
                            MaterialPageRoute(builder: (_) => const AidePage()))),
                    const SizedBox(height: 10),
                    _navBtn(Icons.logout_rounded, 'Quitter',
                        () async {
                      await AuthService.signOut();
                      if (mounted) {
                        Navigator.pushAndRemoveUntil(
                          context,
                          MaterialPageRoute(
                              builder: (_) => const LoginPage()),
                          (_) => false,
                        );
                      }
                    }, color: Colors.white38),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Contrôles zoom + Nord / GPS / Satellite ──────────────────────────────
  Widget _buildZoomControls() {
    return Positioned(
      bottom: 20, right: 28,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Container(
            margin: const EdgeInsets.only(bottom: 8),
            decoration: BoxDecoration(
              color: const Color(0xFF1A1A1A).withOpacity(0.85),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white24),
              boxShadow: [
                BoxShadow(
                    color: Colors.black.withOpacity(0.4), blurRadius: 6)
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                mapIconBtn(Icons.my_location, _goToCurrentLocation,
                    loading: _loading),
                mapDividerV(),
                mapIconBtn(Icons.search_rounded, _showCoordsSearch),
                mapDividerV(),
                mapIconBtn(
                  Icons.straighten,
                  () => setState(() {
                    if (_measuringMode) {
                      _measuringMode = false;
                      _measurePoints.clear();
                    } else {
                      _measuringMode = true;
                    }
                  }),
                  active: _measuringMode,
                  activeColor: const Color(0xFFFFEB3B),
                ),
                mapDividerV(),
                mapIconBtn(Icons.wifi_off_rounded, () async {
                  setState(() => _showLayerPanel = false);
                  await Navigator.push(context, MaterialPageRoute(
                    builder: (_) => TerritoireDownloadPage(
                      initialCenter: _mapController.camera.center,
                      initialZoom: _mapController.camera.zoom,
                      satUrlTemplate: _currentSatUrl().isEmpty ? null : _currentSatUrl(),
                      satSource: _satellite ? _satSource : null,
                      mapboxToken: _mapboxToken,
                    ),
                  ));
                  _reloadTerritoire();
                }, active: false),
                mapDividerV(),
                AnimatedBuilder(
                  animation: _layersGlowAnim,
                  builder: (_, __) => GestureDetector(
                    onTap: () {
                      _layersGlowCtrl.stop();
                      setState(() => _showLayerPanel = !_showLayerPanel);
                    },
                    child: SizedBox(
                      width: 42, height: 36,
                      child: Center(
                        child: Stack(
                          alignment: Alignment.center,
                          children: [
                            if (_layersGlowCtrl.isAnimating)
                              Container(
                                width: 28 + _layersGlowAnim.value * 14,
                                height: 28 + _layersGlowAnim.value * 14,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: const Color(0xFFFF6B35).withOpacity(0.15 + _layersGlowAnim.value * 0.25),
                                  boxShadow: [
                                    BoxShadow(
                                      color: const Color(0xFFFF6B35).withOpacity(0.5 * _layersGlowAnim.value),
                                      blurRadius: 10,
                                      spreadRadius: 2,
                                    ),
                                  ],
                                ),
                              ),
                            Icon(
                              _showLayerPanel ? Icons.layers_clear_rounded : Icons.layers_rounded,
                              size: 20,
                              color: _layersGlowCtrl.isAnimating
                                  ? Color.lerp(Colors.white, const Color(0xFFFF6B35), _layersGlowAnim.value)
                                  : (_showLayerPanel ? const Color(0xFF4A90E2) : Colors.white70),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Container(
            padding:
                const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0xFF1A1A1A).withOpacity(0.85),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: Colors.white24),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.zoom_in, color: Colors.white, size: 22),
                const SizedBox(width: 4),
                SizedBox(
                  width: 110, height: 32,
                  child: ClipRect(
                    child: OverflowBox(
                      maxHeight: 56,
                      alignment: Alignment.center,
                      child: SliderTheme(
                        data: SliderThemeData(
                          activeTrackColor: const Color(0xFFFF6B35),
                          inactiveTrackColor: Colors.white24,
                          thumbColor: Colors.white,
                          overlayShape: SliderComponentShape.noOverlay,
                          thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 9),
                          trackHeight: 4,
                        ),
                        child: Slider(
                          value: _mapZoom.clamp(5.0, 19.0),
                          min: 8.0,
                          max: 19.0,
                          onChanged: (val) {
                            _mapController.move(
                                _mapController.camera.center, val);
                          },
                        ),
                      ),
                    ),
                  ),
                ),
                Text('${((_mapZoom.clamp(5.0, 19.0) - 5.0) / 14.0 * 100).round()}%',
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.bold)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PinTailPainter extends CustomPainter {
  final Color color;
  const _PinTailPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final shadow = Paint()
      ..color = Colors.black.withOpacity(0.30)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 3);
    final fill = Paint()..color = color..style = PaintingStyle.fill;
    final path = ui.Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, 0)
      ..lineTo(size.width / 2, size.height)
      ..close();
    canvas.drawPath(path.shift(const Offset(1, 2)), shadow);
    canvas.drawPath(path, fill);
  }

  @override
  bool shouldRepaint(_PinTailPainter old) => old.color != color;
}

// ─────────────────────────────────────────────────────────────────────────────
// Toast notification (haut de l'écran)
// ─────────────────────────────────────────────────────────────────────────────
class _AppToast extends StatefulWidget {
  final String msg;
  final bool error;
  final VoidCallback onDone;
  const _AppToast({required this.msg, required this.error, required this.onDone});

  @override
  State<_AppToast> createState() => _AppToastState();
}

class _AppToastState extends State<_AppToast>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<Offset> _slide;
  late final Animation<double> _fade;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
        vsync: this, duration: const Duration(milliseconds: 320));
    _slide = Tween<Offset>(
            begin: const Offset(0, -1.2), end: Offset.zero)
        .animate(CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic));
    _fade = CurvedAnimation(parent: _ctrl, curve: Curves.easeOut);
    _ctrl.forward();
    Future.delayed(Duration(seconds: widget.error ? 3 : 2), _dismiss);
  }

  Future<void> _dismiss() async {
    if (!mounted) return;
    await _ctrl.reverse();
    widget.onDone();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent =
        widget.error ? const Color(0xFFFF6B35) : const Color(0xFF4CAF50);
    final top = MediaQuery.of(context).padding.top + 12;
    return Positioned(
      top: top,
      left: 16,
      right: 16,
      child: SlideTransition(
        position: _slide,
        child: FadeTransition(
          opacity: _fade,
          child: Material(
            color: Colors.transparent,
            child: GestureDetector(
              onTap: _dismiss,
              child: Container(
                padding: const EdgeInsets.symmetric(
                    horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: const Color(0xFF1C1C1C),
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: accent.withOpacity(0.45)),
                  boxShadow: [
                    BoxShadow(
                        color: Colors.black.withOpacity(0.45),
                        blurRadius: 14,
                        offset: const Offset(0, 4))
                  ],
                ),
                child: Row(children: [
                  Container(
                    width: 30, height: 30,
                    decoration: BoxDecoration(
                      color: accent.withOpacity(0.22),
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      widget.error
                          ? Icons.warning_amber_rounded
                          : Icons.check_circle_outline,
                      color: accent, size: 17,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(widget.msg,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w500)),
                  ),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PositionArrowPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final fill = Paint()..color = const Color(0xFF4A90E2)..style = PaintingStyle.fill;
    final border = Paint()..color = Colors.white..style = PaintingStyle.stroke..strokeWidth = 2.5;
    final path = ui.Path()
      ..moveTo(cx, 2)
      ..lineTo(cx + 9, cy + 12)
      ..lineTo(cx, cy + 6)
      ..lineTo(cx - 9, cy + 12)
      ..close();
    canvas.drawPath(path, fill);
    canvas.drawPath(path, border);
  }
  @override
  bool shouldRepaint(_PositionArrowPainter old) => false;
}

class _HeadingHaloPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;
    final r = size.width * 0.48;

    final paint = Paint()
      ..shader = RadialGradient(
        colors: [
          const Color(0xFF4A90E2).withOpacity(0.45),
          const Color(0xFF4A90E2).withOpacity(0.0),
        ],
      ).createShader(Rect.fromCircle(center: Offset(cx, cy), radius: r));

    // Cône de 60° pointant vers le haut
    final path = ui.Path()
      ..moveTo(cx, cy)
      ..arcTo(
        Rect.fromCircle(center: Offset(cx, cy), radius: r),
        -2 * pi / 3, // -120° (bord gauche du cône)
        pi / 3,      // balayage 60°
        false,
      )
      ..close();

    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_HeadingHaloPainter old) => false;
}

class _RoadSeg {
  final String cl;
  final List<LatLng> points;
  final double minLat, maxLat, minLon, maxLon;
  const _RoadSeg({
    required this.cl, required this.points,
    required this.minLat, required this.maxLat,
    required this.minLon, required this.maxLon,
  });
}

bool _pointInRing(double lat, double lon, List coords) {
  int count = 0;
  final n = coords.length;
  for (int i = 0, j = n - 1; i < n; j = i++) {
    final xi = (coords[i][0] as num).toDouble();
    final yi = (coords[i][1] as num).toDouble();
    final xj = (coords[j][0] as num).toDouble();
    final yj = (coords[j][1] as num).toDouble();
    if ((yi > lat) != (yj > lat) && lon < (xj - xi) * (lat - yi) / (yj - yi) + xi) {
      count++;
    }
  }
  return count % 2 != 0;
}

Map<String, dynamic>? _ecoPropsAt(double lat, double lon, List features) {
  for (final f in features) {
    final geom = f['geometry'];
    if (geom == null) continue;
    final type = geom['type'] as String? ?? '';
    final coords = geom['coordinates'];
    if (coords == null) continue;
    if (type == 'Polygon') {
      if (_pointInRing(lat, lon, coords[0] as List)) return f['properties'] as Map<String, dynamic>?;
    } else if (type == 'MultiPolygon') {
      for (final poly in coords as List) {
        if (_pointInRing(lat, lon, (poly as List)[0] as List)) return f['properties'] as Map<String, dynamic>?;
      }
    }
  }
  return null;
}

double _ecoScore(Map<String, dynamic>? props, {Map<String, dynamic>? signature}) {
  if (props == null) return 0.0;
  double score = 0.0;
  final drainRaw = props['cl_drai'];
  final drain = drainRaw is int ? drainRaw : int.tryParse(drainRaw?.toString() ?? '') ?? -1;
  if (drain >= 60) score += 0.50;
  else if (drain >= 50) score += 0.40;
  else if (drain >= 40) score += 0.30;
  else if (drain >= 30) score += 0.15;
  final typeEco = (props['type_eco'] as String? ?? '').toLowerCase();
  if (typeEco.startsWith('ms') || typeEco.startsWith('me')) score += 0.10;
  final grEss = (props['gr_ess'] as String? ?? '').toUpperCase();
  if (grEss == 'RE' || grEss == 'BJ' || grEss == 'RX') score += 0.05;

  // Bonus si le terrain correspond à la signature des souilles confirmées par l'utilisateur
  if (signature != null && (signature['count'] as int? ?? 0) > 0) {
    final sigDrain = signature['drain'] as int? ?? -1;
    final sigEss = (signature['ess'] as String? ?? '').toUpperCase();
    final sigEco = (signature['eco'] as String? ?? '').toUpperCase();
    if (sigDrain >= 0 && (drain - sigDrain).abs() <= 10) score += 0.20;
    if (sigEss.isNotEmpty && grEss == sigEss) score += 0.15;
    if (sigEco.isNotEmpty && typeEco.toUpperCase().startsWith(sigEco)) score += 0.10;
  }

  return score.clamp(0.0, 1.0);
}

// Flood-fill pour mesurer la taille d'un cluster de pixels humides
int _clusterSize(int sx, int sy, int w, int h, Uint8List bytes, int threshold, Set<int> visited) {
  final stack = <(int, int)>[(sx, sy)];
  int size = 0;
  while (stack.isNotEmpty && size < 400) {
    final (x, y) = stack.removeLast();
    if (x < 0 || x >= w || y < 0 || y >= h) continue;
    final key = y * w + x;
    if (visited.contains(key)) continue;
    final idx = key * 4;
    final r = bytes[idx]; final g = bytes[idx + 1]; final b = bytes[idx + 2]; final a = bytes[idx + 3];
    if (a < 64 || r > 240 && g > 240 && b > 240) continue;
    if (b - ((r + g) >> 1) < threshold) continue;
    visited.add(key);
    size++;
    stack.addAll([(x+1,y),(x-1,y),(x,y+1),(x,y-1)]);
  }
  return size;
}

List<List<double>> _analyzeTWIPixels(Map<String, dynamic> args) {
  final bytes = args['bytes'] as Uint8List;
  final w = args['width'] as int;
  final h = args['height'] as int;
  final minLat = args['minLat'] as double;
  final maxLat = args['maxLat'] as double;
  final minLon = args['minLon'] as double;
  final maxLon = args['maxLon'] as double;
  final ecoFeatures = args['ecoFeatures'] as List? ?? [];
  final signature = args['signature'] as Map<String, dynamic>?;

  const twiThreshold = 25;
  // Taille max de cluster : au-delà = lac/rivière
  const maxClusterPx = 300;
  final maxResults = args['maxResults'] as int? ?? 5;
  final minDistFactor = args['minDistFactor'] as int? ?? 5;

  final scored = <(int, int, int)>[];
  for (int y = 0; y < h; y++) {
    for (int x = 0; x < w; x++) {
      final idx = (y * w + x) * 4;
      final a = bytes[idx + 3];
      if (a < 64) continue;
      final r = bytes[idx]; final g = bytes[idx + 1]; final b = bytes[idx + 2];
      if (r > 240 && g > 240 && b > 240) continue;

      final score = b - ((r + g) >> 1);
      if (score > twiThreshold) scored.add((x, y, score));
    }
  }
  if (scored.isEmpty) return [];

  // Trier par score décroissant
  scored.sort((a, b) => b.$3.compareTo(a.$3));

  // Clustering glouton avec filtre de taille (exclure lacs/grandes zones humides)
  final minDist = w ~/ minDistFactor;
  final clusterVisited = <int>{};
  final result = <(int, int, int)>[];

  for (final p in scored) {
    final tooClose = result.any((r) {
      final dx = p.$1 - r.$1; final dy = p.$2 - r.$2;
      return dx * dx + dy * dy < minDist * minDist;
    });
    if (tooClose) continue;

    // Vérifier que ce pixel n'appartient pas à un très grand cluster (lac/rivière)
    final sz = _clusterSize(p.$1, p.$2, w, h, bytes, twiThreshold, {...clusterVisited});
    if (sz > maxClusterPx) continue; // trop grand = plan d'eau

    result.add(p);
    if (result.length >= maxResults) break;
  }

  if (result.isEmpty) return [];
  final maxTwi = result.fold<int>(1, (m, p) => p.$3 > m ? p.$3 : m);

  return result.map((r) {
    final lat = maxLat - (r.$2 / h) * (maxLat - minLat);
    final lon = minLon + (r.$1 / w) * (maxLon - minLon);
    final twiNorm = (r.$3 / maxTwi).clamp(0.0, 1.0);
    final eco = _ecoScore(
      ecoFeatures.isNotEmpty ? _ecoPropsAt(lat, lon, ecoFeatures) : null,
      signature: signature,
    );
    final combined = ecoFeatures.isNotEmpty
        ? (twiNorm * 0.65 + eco * 0.35).clamp(0.0, 1.0)
        : twiNorm;
    return [lat, lon, combined];
  }).toList();
}
