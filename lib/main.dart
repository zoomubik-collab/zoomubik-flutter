import "package:flutter/material.dart";
import "package:flutter/services.dart";
import "package:flutter_inappwebview/flutter_inappwebview.dart";
import "package:firebase_core/firebase_core.dart";
import "package:firebase_messaging/firebase_messaging.dart";
import "package:firebase_analytics/firebase_analytics.dart";
import "package:flutter_local_notifications/flutter_local_notifications.dart";
import "package:vibration/vibration.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:geolocator/geolocator.dart";
import "dart:async";
import "dart:collection";
import "dart:convert";
import "dart:io" show Platform, InternetAddress, SocketException;
import "dart:math" as math;
import "package:http/http.dart" as http;
import "package:share_plus/share_plus.dart";
import "package:image_picker/image_picker.dart";
import "package:image_picker_android/image_picker_android.dart";
import "package:image_picker_platform_interface/image_picker_platform_interface.dart";
import "package:in_app_review/in_app_review.dart";
import "package:url_launcher/url_launcher.dart";
import "firebase_options.dart";

// ==================== NOTIFICACIONES LOCALES (Android) ====================
// En segundo plano / app cerrada, FCM pinta una notificación sosa (cuadrado gris,
// sin banner emergente, sin color). Para que Android se parezca a iOS construimos
// NOSOTROS la notificación con flutter_local_notifications: canal de importancia
// ALTA (heads-up), icono grande a color (@mipmap/ic_launcher), imagen grande
// opcional y color de marca. iOS NO se toca: lo sigue pintando el sistema.
// Requisito en el servidor: mandar el push a Android como DATA-ONLY (sin bloque
// "notification"), con las claves type/url/title/body/image en "data". Si llega
// un bloque "notification", Android lo auto-muestra y saldría duplicado.
final FlutterLocalNotificationsPlugin _localNotif = FlutterLocalNotificationsPlugin();

const AndroidNotificationChannel _canalZoomubik = AndroidNotificationChannel(
  'zoomubik_avisos_v2',
  'Avisos de Zoomubik',
  description: 'Mensajes nuevos y anuncios',
  importance: Importance.high, // ← esto hace que salte el banner (heads-up)
);

// Canal SIN sonido ni vibración, para los push de noche (23:00-8:00). El servidor
// (zoomubik-messages.php v7.2.0) manda data.silencioso = '1' en ese horario. Un
// canal de Android no puede cambiar de sonido una vez creado, por eso es un canal
// aparte y no un ajuste del canal normal. Importance.high con playSound y
// enableVibration a false: el banner emergente SALE (igual que en iOS), pero sin
// sonido ni vibración.
const AndroidNotificationChannel _canalSilencioso = AndroidNotificationChannel(
  'zoomubik_silencioso',
  'Avisos silenciosos (noche)',
  description: 'Avisos que llegan de noche, sin sonido ni vibración',
  importance: Importance.high,
  playSound: false,
  enableVibration: false,
);

// Inicializa el plugin. Se llama tanto en el isolate principal (con onTap) como
// en el isolate de segundo plano (sin onTap; el tap se recoge al abrir la app).
Future<void> _initLocalNotif({void Function(NotificationResponse)? onTap}) async {
  const androidInit = AndroidInitializationSettings('ic_stat_zoomubik');
  const iosInit = DarwinInitializationSettings(
    requestAlertPermission: false,
    requestBadgePermission: false,
    requestSoundPermission: false,
  );
  await _localNotif.initialize(
    const InitializationSettings(android: androidInit, iOS: iosInit),
    onDidReceiveNotificationResponse: onTap,
  );
  final androidImpl = _localNotif
      .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>();
  await androidImpl?.createNotificationChannel(_canalZoomubik);
  await androidImpl?.createNotificationChannel(_canalSilencioso);
}

// Construye y muestra la notificación en Android a partir del "data" del push.
Future<void> _mostrarNotifLocal(RemoteMessage message) async {
  if (!Platform.isAndroid) return; // iOS lo pinta el sistema
  final data = message.data;
  final title = (data['title'] ?? message.notification?.title ?? 'Zoomubik').toString();
  final body  = (data['body']  ?? message.notification?.body  ?? '').toString();
  final imageUrl = (data['image'] ?? '').toString();
  // De noche el servidor marca el push como silencioso: va por el canal sin sonido.
  final silencioso = (data['silencioso'] ?? '').toString() == '1';
  final canal = silencioso ? _canalSilencioso : _canalZoomubik;

  const largeIcon = DrawableResourceAndroidBitmap('@mipmap/ic_launcher'); // icono a color
  StyleInformation? style;

  // Imagen grande opcional (p. ej. foto del anuncio): hay que descargarla.
  if (imageUrl.isNotEmpty) {
    try {
      final resp = await http.get(Uri.parse(imageUrl)).timeout(const Duration(seconds: 8));
      if (resp.statusCode == 200) {
        style = BigPictureStyleInformation(
          ByteArrayAndroidBitmap(resp.bodyBytes),
          largeIcon: largeIcon,
          contentTitle: title,
          summaryText: body,
        );
      }
    } catch (_) {/* si falla la imagen, notificación normal */}
  }

  final androidDetails = AndroidNotificationDetails(
    canal.id,
    canal.name,
    channelDescription: canal.description,
    importance: Importance.high, // el banner sale también de noche; el silencio lo da el canal
    priority: Priority.high,
    playSound: !silencioso,
    enableVibration: !silencioso,
    icon: 'ic_stat_zoomubik',        // icono pequeño monocromo (obligatorio en Android)
    color: const Color(0xFF15418A),  // tiñe el icono pequeño y el título
    largeIcon: largeIcon,            // icono grande a color = aspecto iOS
    styleInformation: style,
  );

  await _localNotif.show(
    message.hashCode,
    title,
    body,
    NotificationDetails(android: androidDetails),
    payload: (data['url'] ?? '').toString(), // destino al pulsar
  );
}

@pragma("vm:entry-point")
Future<void> _firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  // Mismo guard que en main(): con el plugin de google-services aplicado,
  // Android ya ha inicializado [DEFAULT] y reinicializar lanza duplicate-app.
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
    }
  } catch (e) {
    debugPrint("[FCM bg] initializeApp fallo: $e");
  }
  // Construir la notificación bonita en Android (segundo plano / app cerrada).
  try {
    await _initLocalNotif();
    await _mostrarNotifLocal(message);
  } catch (e) {
    debugPrint("[FCM bg] notif local fallo: $e");
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Photo Picker de Android: no requiere READ_MEDIA_IMAGES/VIDEO.
  // Sin esto, image_picker usa el selector antiguo y sí los necesita.
  if (Platform.isAndroid) {
    final ImagePickerPlatform impl = ImagePickerPlatform.instance;
    if (impl is ImagePickerAndroid) {
      impl.useAndroidPhotoPicker = true;
    }
  }

  // NADA de lo que hay aqui puede impedir que la app arranque. Antes, un fallo
  // o un cuelgue de Firebase dejaba la pantalla en blanco porque el await se
  // quedaba colgado y nunca se llegaba a runApp().
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform)
          .timeout(const Duration(seconds: 10));
    }
  } catch (e) {
    debugPrint("[Firebase] initializeApp fallo: $e");
  }

  // Sin await: si GA4 tarda o falla, la app no se queda esperando.
  try {
    FirebaseAnalytics.instance.logAppOpen().catchError((e) {
      debugPrint("[Analytics] logAppOpen fallo: $e");
    });
  } catch (e) {
    debugPrint("[Analytics] no disponible: $e");
  }

  try {
    FirebaseMessaging.onBackgroundMessage(_firebaseMessagingBackgroundHandler);
  } catch (e) {
    debugPrint("[FCM] onBackgroundMessage fallo: $e");
  }

  runApp(const ZoomubikApp());
}

class ZoomubikApp extends StatelessWidget {
  const ZoomubikApp({super.key});
  @override
  Widget build(BuildContext context) {
    return const MaterialApp(home: WebPage());
  }
}

// ==================== DATOS ====================

const Map<String, String> kProvincias = {
  'almeria': 'Almería', 'cadiz': 'Cádiz', 'cordoba': 'Córdoba',
  'granada': 'Granada', 'huelva': 'Huelva', 'jaen': 'Jaén',
  'malaga': 'Málaga', 'sevilla': 'Sevilla', 'huesca': 'Huesca',
  'teruel': 'Teruel', 'zaragoza': 'Zaragoza', 'asturias': 'Asturias',
  'baleares': 'Baleares', 'barcelona': 'Barcelona', 'girona': 'Girona',
  'lleida': 'Lleida', 'tarragona': 'Tarragona', 'cuenca': 'Cuenca',
  'guadalajara': 'Guadalajara', 'toledo': 'Toledo', 'ciudad-real': 'Ciudad Real',
  'albacete': 'Albacete', 'badajoz': 'Badajoz', 'caceres': 'Cáceres',
  'a-coruna': 'A Coruña', 'lugo': 'Lugo', 'ourense': 'Ourense',
  'pontevedra': 'Pontevedra', 'madrid': 'Madrid', 'murcia': 'Murcia',
  'navarra': 'Navarra', 'alava': 'Álava', 'guipuzcoa': 'Guipúzcoa',
  'vizcaya': 'Vizcaya', 'la-rioja': 'La Rioja', 'cantabria': 'Cantabria',
  'segovia': 'Segovia',
  'soria': 'Soria', 'valladolid': 'Valladolid', 'avila': 'Ávila',
  'burgos': 'Burgos', 'leon': 'León', 'palencia': 'Palencia',
  'salamanca': 'Salamanca', 'zamora': 'Zamora', 'alicante': 'Alicante',
  'castellon': 'Castellón', 'valencia': 'Valencia',
  'las-palmas': 'Las Palmas', 'santa-cruz-de-tenerife': 'Santa Cruz de Tenerife',
  'ceuta': 'Ceuta', 'melilla': 'Melilla',
};

// Coordenadas (lat, lng) del centro de cada provincia
const Map<String, List<double>> kProvinciaCoords = {
  'almeria':       [36.8381, -2.4597],
  'cadiz':         [36.5298, -6.2924],
  'cordoba':       [37.8882, -4.7794],
  'granada':       [37.1773, -3.5986],
  'huelva':        [37.2614, -6.9447],
  'jaen':          [37.7796, -3.7849],
  'malaga':        [36.7213, -4.4214],
  'sevilla':       [37.3891, -5.9845],
  'huesca':        [42.1401, -0.4087],
  'teruel':        [40.3457, -1.1065],
  'zaragoza':      [41.6488, -0.8891],
  'asturias':      [43.3614, -5.8593],
  'baleares':      [39.5696, 2.6502],
  'barcelona':     [41.3851, 2.1734],
  'girona':        [41.9794, 2.8214],
  'lleida':        [41.6176, 0.6200],
  'tarragona':     [41.1189, 1.2445],
  'cuenca':        [40.0704, -2.1374],
  'guadalajara':   [40.6333, -3.1669],
  'toledo':        [39.8628, -4.0273],
  'ciudad-real':   [38.9848, -3.9274],
  'albacete':      [38.9943, -1.8585],
  'badajoz':       [38.8794, -6.9707],
  'caceres':       [39.4753, -6.3725],
  'a-coruna':      [43.3623, -8.4115],
  'lugo':          [43.0097, -7.5567],
  'ourense':       [42.3401, -7.8645],
  'pontevedra':    [42.4310, -8.6444],
  'madrid':        [40.4168, -3.7038],
  'murcia':        [37.9922, -1.1307],
  'navarra':       [42.8125, -1.6458],
  'alava':         [42.8467, -2.6716],
  'guipuzcoa':     [43.3183, -1.9812],
  'vizcaya':       [43.2630, -2.9350],
  'la-rioja':      [42.4627, -2.4451],
  'cantabria':     [43.4623, -3.8100],
  'segovia':       [40.9429, -4.1088],
  'soria':         [41.7665, -2.4790],
  'valladolid':    [41.6523, -4.7245],
  'avila':         [40.6566, -4.6817],
  'burgos':        [42.3439, -3.6970],
  'leon':          [42.5987, -5.5671],
  'palencia':      [42.0095, -4.5288],
  'salamanca':     [40.9701, -5.6635],
  'zamora':        [41.5036, -5.7448],
  'alicante':      [38.3452, -0.4810],
  'castellon':     [39.9864, -0.0513],
  'valencia':      [39.4699, -0.3763],
  'las-palmas':              [28.1235, -15.4363],
  'santa-cruz-de-tenerife':  [28.4636, -16.2518],
  'ceuta':         [35.8894, -5.3213],
  'melilla':       [35.2923, -2.9381],
};

// Calcula distancia Haversine entre dos puntos
double _distanceKm(double lat1, double lng1, double lat2, double lng2) {
  const r = 6371.0;
  final dLat = (lat2 - lat1) * math.pi / 180;
  final dLng = (lng2 - lng1) * math.pi / 180;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * math.pi / 180) * math.cos(lat2 * math.pi / 180) *
      math.sin(dLng / 2) * math.sin(dLng / 2);
  final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
  return r * c;
}

// Encuentra la provincia más cercana a unas coordenadas
String _findNearestProvincia(double lat, double lng) {
  String nearest = 'madrid';
  double minDist = double.infinity;
  kProvinciaCoords.forEach((slug, coords) {
    final d = _distanceKm(lat, lng, coords[0], coords[1]);
    if (d < minDist) {
      minDist = d;
      nearest = slug;
    }
  });
  return nearest;
}

// Categorías unificadas: una sola lista donde cada categoría tiene
// dos posibles destinos (buscador y/o propietario)
class CategoriaUnificada {
  final String label;
  final String emoji;
  final String? buscadorSlug;
  final String? propietarioSlug;
  const CategoriaUnificada({
    required this.label,
    required this.emoji,
    this.buscadorSlug,
    this.propietarioSlug,
  });
}

const List<CategoriaUnificada> kCategorias = [
  CategoriaUnificada(
    label: 'Vivienda en alquiler', emoji: '🏠',
    buscadorSlug: 'desean-alquilar-vivienda',
    propietarioSlug: 'alquilo-vivienda',
  ),
  CategoriaUnificada(
    label: 'Vivienda en venta', emoji: '🏡',
    buscadorSlug: 'desean-comprar-vivienda',
    propietarioSlug: 'vendo-vivienda',
  ),
  CategoriaUnificada(
    label: 'Habitación en alquiler', emoji: '🛏️',
    buscadorSlug: 'desean-alquilar-habitacion',
    propietarioSlug: 'alquilo-habitacion',
  ),
  CategoriaUnificada(
    label: 'Garaje en alquiler', emoji: '🚗',
    buscadorSlug: 'desean-alquilar-plaza-de-garaje',
    propietarioSlug: 'alquilo-garaje',
  ),
  CategoriaUnificada(
    label: 'Garaje en venta', emoji: '🅿️',
    buscadorSlug: 'desean-comprar-plaza-de-garaje',
    propietarioSlug: 'vendo-garaje',
  ),
  CategoriaUnificada(
    label: 'Compartir garaje', emoji: '🔑',
    buscadorSlug: 'desean-compartir-garaje',
    propietarioSlug: 'comparto-garaje',
  ),
];

class Categoria {
  final String slug;
  final String label;
  final String emoji;
  const Categoria({required this.slug, required this.label, required this.emoji});
}

const List<Categoria> kBuscadores = [
  Categoria(slug: 'desean-alquilar-vivienda',       label: 'Alquilar vivienda',       emoji: '🏠'),
  Categoria(slug: 'desean-comprar-vivienda',         label: 'Comprar vivienda',         emoji: '🏡'),
  Categoria(slug: 'desean-compartir-piso',           label: 'Compartir piso',           emoji: '🤝'),
  Categoria(slug: 'desean-alquilar-habitacion',      label: 'Alquilar habitación',      emoji: '🛏️'),
  Categoria(slug: 'desean-alquilar-plaza-de-garaje', label: 'Alquilar plaza de garaje', emoji: '🚗'),
  Categoria(slug: 'desean-comprar-plaza-de-garaje',  label: 'Comprar plaza de garaje',  emoji: '🅿️'),
  Categoria(slug: 'desean-compartir-garaje',         label: 'Compartir garaje',         emoji: '🔑'),
];

const List<Categoria> kPropietarios = [
  Categoria(slug: 'alquilo-vivienda',    label: 'Alquilo vivienda',    emoji: '🏠'),
  Categoria(slug: 'vendo-vivienda',      label: 'Vendo vivienda',      emoji: '🏡'),
  Categoria(slug: 'alquilo-habitacion',  label: 'Alquilo habitación',  emoji: '🛏️'),
  Categoria(slug: 'alquilo-garaje',      label: 'Alquilo garaje',      emoji: '🚗'),
  Categoria(slug: 'vendo-garaje',        label: 'Vendo garaje',        emoji: '🅿️'),
  Categoria(slug: 'comparto-garaje',     label: 'Comparto garaje',     emoji: '🔑'),
];

// ==================== TABS ====================

int _tabFromUrl(String url, {bool esProfesional = false, String? fichaProfesionalUrl}) {
  if (esProfesional && fichaProfesionalUrl != null && fichaProfesionalUrl.isNotEmpty && url.contains(fichaProfesionalUrl)) return 1;
  if (url.contains('/mis-favoritos')) return 1;
  if (url.contains('/profesionales/mi-panel')) return 2;
  if (url.contains('/profesionales/registro')) return 2;
  if (url.contains('abrir_publicar')) return 2;
  if (url.contains('/mensajes-privados')) return 3;
  if (url.contains('/notificaciones')) return 5;
  if (url.contains('/account') || url.contains('/ajustes') || url.contains('/mis-ofertas') || url.contains('/mis-anuncios') || url.contains('/mi-avatar') || url.contains('/mi-perfil')) return 4;
  return 0;
}

// CSS inyectado al inicio para evitar parpadeo del footer web
const String kHideWebFooterCSS = """
  .mobile-footer-sticky { display: none !important; visibility: hidden !important; }
  body #ast-scroll-top.ast-scroll-top { bottom: 8px !important; right: 12px !important; }
""";

// ==================== PÁGINA PRINCIPAL ====================

class WebPage extends StatefulWidget {
  const WebPage({super.key});
  @override
  State<WebPage> createState() => _WebPageState();
}

class _WebPageState extends State<WebPage> with WidgetsBindingObserver {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();
  InAppWebViewController? _controller;
  PullToRefreshController? _pullToRefreshController;
  String? _fcmToken;
  // user_id para el que ya se confirmo (200) el guardado del token, para no
  // reenviarlo en cada comprobacion de sesion.
  int _tokenSentForUser = 0;
  int _lastUserId = 0;
  int _zeroStrikes = 0;
  String? _avatarUrl;
  bool _esProfesional = false;
  // Estado real de la ficha: '', 'pendiente', 'activo', 'pausado' o 'rechazado'.
  // Hace falta aparte de _esProfesional porque la cuenta ES profesional desde
  // que se registra, pero su ficha publica solo existe cuando esta 'activo'.
  String _estadoProfesional = '';
  // Se registro como profesional pero aun no ha enviado la ficha: se comporta
  // como profesional, y lo util para el es terminar el alta, no ver nada.
  bool _soloIntencionProf = false;
  String? _fichaProfesionalUrl;
  int _unreadCount = 0;
  int _notifCount = 0;
  bool _isLoading = true;
  String _currentUrl = "https://zoomubik.com";
  int _selectedTab = 0;

  bool _monitorActive = false;
  bool _appActive = true;          // app en primer plano
  DateTime? _lastBackPress;        // doble atrás para salir (Android)
  bool _isOffline = false;
  // Mientras se abre la cámara/galería nativa la app va a segundo plano.
  // Este flag evita que, al reanudar, se recargue el WebView y se pierda el
  // modal abierto (y con él la foto que acaba de tomarse).
  bool _esperandoMedia = false;
  // Ultima vez que vibro el mapa en Android (ver el handler 'haptic').
  DateTime _ultimaVibracion = DateTime.fromMillisecondsSinceEpoch(0);
  String _provinciaSeleccionada = 'madrid';
  bool _navigatedFromDrawer = false;
  // Destino de una notificación pulsada antes de que el WebView esté listo.
  String? _pendingNotifUrl;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _pullToRefreshController = PullToRefreshController(
      settings: PullToRefreshSettings(color: const Color(0xFF3BA1DA)),
      onRefresh: () async => await _controller?.reload(),
    );
    _loadOrDetectProvincia();
    _initPushNotifications();
  }

  // true en cuanto se ha detectado la provincia por GPS en esta sesion. Mientras
  // sea false, al volver a la app (resumed) se reintenta: en la primera
  // instalacion el usuario suele contestar el permiso de ubicacion DESPUES de que
  // la deteccion haya terminado, y entonces se quedaba en Madrid hasta el
  // siguiente arranque.
  bool _provinciaDetectada = false;
  bool _detectandoProvincia = false;

  // Android no deja pedir DOS permisos a la vez: si salen a la vez el de
  // notificaciones y el de ubicacion, uno se descarta sin mostrarse (en la primera
  // instalacion no salia el de ubicacion hasta el siguiente arranque). Por eso la
  // ubicacion espera a que termine el dialogo de notificaciones.
  final Completer<void> _permisosNotifListos = Completer<void>();
  void _marcarPermisosNotifListos() {
    if (!_permisosNotifListos.isCompleted) _permisosNotifListos.complete();
  }

  Future<void> _loadOrDetectProvincia() async {
    if (_detectandoProvincia) return;
    _detectandoProvincia = true;
    try {
      await _loadOrDetectProvinciaInterno();
    } finally {
      _detectandoProvincia = false;
    }
  }

  Future<void> _loadOrDetectProvinciaInterno() async {
    final prefs = await SharedPreferences.getInstance();
    final guardado = prefs.getString('provincia_seleccionada');
    final manual = prefs.getBool('provincia_manual') ?? false;

    // Migración: el slug antiguo 'corunha' no existe en la web (llevaba a Madrid).
    if (guardado == 'corunha') {
      await prefs.setString('provincia_seleccionada', 'a-coruna');
    }
    // 'final' es necesario: Dart solo garantiza que no es nulo dentro de los
    // setState() de abajo si la variable no puede cambiar.
    final String? saved = (guardado == 'corunha') ? 'a-coruna' : guardado;

    // Si el usuario eligió la provincia A MANO, respetamos su elección y no detectamos.
    if (manual && saved != null && kProvincias.containsKey(saved)) {
      setState(() => _provinciaSeleccionada = saved);
      return;
    }

    // Mostramos de momento la guardada (o Madrid por defecto) para no quedar en blanco
    // mientras se intenta detectar.
    if (saved != null && kProvincias.containsKey(saved)) {
      setState(() => _provinciaSeleccionada = saved);
    }

    // Intentamos detectar la ubicación SIEMPRE que NO sea elección manual,
    // para corregir provincias antiguas o por defecto (ej. quedarse en "madrid").
    try {
      bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) return;
      try {
        await _permisosNotifListos.future.timeout(const Duration(seconds: 30));
        await Future.delayed(const Duration(milliseconds: 400)); // deja cerrar el dialogo
      } catch (_) {}
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
        if (permission == LocationPermission.denied) return;
      }
      if (permission == LocationPermission.deniedForever) return;
      // 1) Ultima posicion conocida: es instantanea. 2) Si no hay (movil recien
      // instalado, sin ninguna app que haya pedido ubicacion), se pide una nueva:
      // el primer GPS fix en frio puede tardar bastante mas de los 8 s de antes,
      // que era justo lo que dejaba la barra lateral en "Madrid".
      Position? position;
      try {
        position = await Geolocator.getLastKnownPosition();
      } catch (_) {}
      position ??= await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.low,
      ).timeout(const Duration(seconds: 25));
      final detected = _findNearestProvincia(position.latitude, position.longitude);
      await prefs.setString('provincia_seleccionada', detected);
      _provinciaDetectada = true;
      // NO marcamos 'provincia_manual': sigue siendo detección automática.
      if (mounted) setState(() => _provinciaSeleccionada = detected);
    } catch (e) {
      // Si falla, se queda la guardada o Madrid por defecto.
    }
  }

  Future<void> _saveProvincia(String slug) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('provincia_seleccionada', slug);
    // El usuario la eligió a mano: a partir de ahora respetamos su elección
    // y la detección automática deja de sobreescribirla.
    await prefs.setBool('provincia_manual', true);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  /// Comprueba que el WebView sigue vivo tras volver de segundo plano.
  /// Si no responde en 2 s o la página está vacía, recarga (o recarga la URL
  /// actual si el reload no basta).
  Future<void> _comprobarWebViewVivo() async {
    final c = _controller;
    if (c == null) return;
    bool vivo = false;
    try {
      final r = await c.evaluateJavascript(source: """
        (function() {
          if (typeof document === 'undefined' || !document.body) return 'vacio';
          if (document.body.children.length === 0) return 'vacio';
          document.dispatchEvent(new Event('zm_app_resumed'));
          return 'ok';
        })();
      """).timeout(const Duration(seconds: 2));
      vivo = (r == 'ok');
    } catch (_) {
      vivo = false;
    }
    if (!vivo && mounted) _recargarWebViewMuerto();
  }

  void _recargarWebViewMuerto() {
    final c = _controller;
    if (c == null) return;
    if (mounted) setState(() { _isLoading = true; _isOffline = false; });
    final url = _currentUrl.isNotEmpty ? _currentUrl : 'https://zoomubik.com';
    // loadUrl en vez de reload(): si el proceso murió, reload() puede no hacer nada.
    c.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Pausamos el sondeo cuando la app no está en primer plano:
    // ahorra batería del usuario y peticiones al servidor.
    _appActive = (state == AppLifecycleState.resumed);
    // Al irse a segundo plano, guardar la sesion: es el ultimo momento seguro
    // antes de que el sistema pueda matar la app.
    if (state == AppLifecycleState.paused && _lastUserId > 0) {
      _saveCookies();
    }
    // Si estamos volviendo de la cámara/galería nativa, NO tocar el WebView:
    // un reload aquí destruiría el modal abierto y la foto recién tomada se
    // perdería (la promesa del handler quedaría huérfana). El handler se encarga
    // de refrescar la vista al terminar.
    if (_esperandoMedia) return;
    if (state == AppLifecycleState.resumed && _controller != null) {
      // Android/iOS pueden matar el proceso del WebView mientras la app está en
      // segundo plano (poca memoria). Al volver queda la pantalla en blanco y
      // evaluateJavascript no falla: se queda colgado o devuelve null. Por eso
      // se hace una comprobación con tiempo límite y, si la página no responde
      // o está vacía, se recarga.
      _comprobarWebViewVivo();
      _hideAppBanners(_controller!);
      _checkAndSendToken();
      // 1.2.12: el estado profesional/particular pudo cambiar mientras la app
      // estaba en segundo plano (cuenta cambiada desde el navegador).
      if (_lastUserId > 0) { _fetchEsProfesional(_lastUserId, recargarSiCambia: true); }
    }
    // Primera instalacion: si aun no se ha podido detectar la provincia (permiso
    // contestado tarde, GPS en frio...), se reintenta al volver a la app.
    if (state == AppLifecycleState.resumed && !_provinciaDetectada) {
      _loadOrDetectProvincia();
    }
  }

  void _navegarACategoria(String categoriaSlug) {
    final url = 'https://zoomubik.com/$categoriaSlug/$_provinciaSeleccionada/';
    _navigatedFromDrawer = true;
    Navigator.of(context).pop();
    _controller?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  void _navegarAPublicarProvincia() {
    final url = 'https://zoomubik.com/provincias/$_provinciaSeleccionada/';
    _navigatedFromDrawer = true;
    Navigator.of(context).pop();
    _controller?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
    setState(() => _selectedTab = 2);
  }

  void _navigateTo(String url) {
    _controller?.loadUrl(urlRequest: URLRequest(url: WebUri(url)));
  }

  // ==================== TAB BAR ====================

  Future<void> _onTabTapped(int index) async {
    // Tabs que requieren login (todos menos Inicio y Publicar).
    if (_lastUserId == 0 && index != 0 && index != 2) {
      // Reconfirmar antes de bloquear: la comprobación de fondo pudo no haber corrido aún
      // o haber fallado por red. Solo bloqueamos si el servidor confirma que NO hay sesión.
      final uid = await _getUserIdViaAjax();
      if (uid != null && uid > 0) {
        _lastUserId = uid;
        _zeroStrikes = 0;
        _fetchUserAvatar(uid);
        if (mounted) setState(() {});
        // Hay sesión: seguimos sin bloquear.
      } else if (uid == 0) {
        _triggerLoginModal();
        return;
      }
      // uid == null (no se pudo comprobar): dejamos pasar; la web mostrará login si hiciera falta.
    }
    if (index == 2) {
      if (_esProfesional) {
        // Profesional: el botón central abre su panel, no el modal de publicar.
        // Si aún no ha enviado la ficha, el panel está vacío: se le lleva a
        // terminar el alta, que es lo único que le sirve en ese momento.
        setState(() => _selectedTab = 2);
        _navigateTo(_soloIntencionProf
            ? 'https://zoomubik.com/profesionales/registro/'
            : 'https://zoomubik.com/profesionales/mi-panel/');
        return;
      }
      // Publicar: llamar a la función JS abrirModalProvincias(), o navegar si no existe
      _controller?.evaluateJavascript(source: """
        (function() {
          if (typeof abrirModalProvincias === 'function') {
            abrirModalProvincias();
          } else {
            window.location.href = 'https://zoomubik.com/?abrir_publicar=1';
          }
        })();
      """);
      return;
    }
    if (index == 4) {
      // 1.2.14: antes de abrir "Mi cuenta" se confirma la sesion con el servidor.
      // Tras cerrar sesion (o si el WebView pierde la cookie) la app tarda hasta
      // ~25 s en darse cuenta y el desplegable salia sin usuario, tapando el login.
      // Si el servidor dice 0 se abre el login; si no responde (null) se mantiene
      // lo que ya sabiamos, para no echar a nadie por un fallo de red.
      int? uidCuenta;
      try {
        uidCuenta = await _getUserIdViaAjax().timeout(const Duration(milliseconds: 1500));
      } catch (_) {
        uidCuenta = null;
      }
      if (uidCuenta == 0 || (uidCuenta == null && _lastUserId == 0)) {
        _triggerLoginModal();
        return;
      }
      _showCuentaSheet();
      return;
    }
    setState(() => _selectedTab = index);
    final urls = [
      'https://zoomubik.com/',
      // Sin la ficha 'activa' no hay pagina publica que abrir (los listados
      // filtran por estado), asi que se le lleva a su panel en vez de a un 404.
      _esProfesional
          ? (_soloIntencionProf
              ? 'https://zoomubik.com/profesionales/registro/'
              : ((_estadoProfesional == 'activo' && _fichaProfesionalUrl != null && _fichaProfesionalUrl!.isNotEmpty)
                  ? _fichaProfesionalUrl!
                  : 'https://zoomubik.com/profesionales/mi-panel/'))
          : 'https://zoomubik.com/mis-favoritos/',
      '',
      'https://zoomubik.com/mensajes-privados/',
      'https://zoomubik.com/ajustes/',
    ];
    _navigateTo(urls[index]);
  }

  void _triggerLoginModal() async {
    // Antes de abrir el login, limpiar las cookies de sesión "a medias" que el
    // WebView de Android puede dejar corruptas (causa del "usuario o contraseña
    // incorrecta" al re-loguearse). Así el login parte de un estado limpio.
    await _borrarCookiesSesion();
    _controller?.evaluateJavascript(source: """
      (function() {
        // Modal global del header (el correcto: Google + Apple + email)
        if (typeof window.abrirGlobalLoginModal === 'function') {
          window.abrirGlobalLoginModal();
          return;
        }
        if (typeof window.openLoginModal === 'function') {
          window.openLoginModal();
          return;
        }
        // Fallback 1: modal del footer
        var modal = document.getElementById('footer-login-modal');
        if (modal) {
          modal.style.display = 'flex';
          return;
        }
        // Fallback 2: click en el botón aunque esté oculto
        var btn = document.querySelector('#cuenta-menu-login-btn, .cuenta-menu-btn-login');
        if (btn) { btn.click(); return; }
        // Último recurso: navegar
        window.location.href = 'https://zoomubik.com/login/';
      })();
    """);
  }

  // true desde el primer toque hasta que el desplegable se cierra. Sin esto, cada
  // toque impaciente mientras se descargaba la foto lanzaba OTRA apertura y el
  // desplegable salía 3 o 4 veces apilado.
  bool _cuentaSheetEnCurso = false;

  void _showCuentaSheet() async {
    if (_cuentaSheetEnCurso) return;
    _cuentaSheetEnCurso = true;
    try {
      // Esperar a la foto para que el desplegable salga ya con la foto nueva
      // (su builder no se entera si llega después), pero como MUCHO 700 ms: si la
      // red va lenta se abre igualmente con la que haya y la nueva queda lista
      // para la próxima vez.
      if (_lastUserId > 0) {
        try {
          await _fetchUserAvatar(_lastUserId).timeout(const Duration(milliseconds: 700));
        } catch (_) {}
      }
      // 1.2.12: estado profesional al dia antes de dibujar el menu (max 1 s).
      if (_lastUserId > 0) {
        try {
          await _fetchEsProfesional(_lastUserId, recargarSiCambia: true).timeout(const Duration(seconds: 1));
        } catch (_) {}
      }
      if (!mounted) {
        _cuentaSheetEnCurso = false;
        return;
      }
      await _abrirCuentaSheet();
    } finally {
      _cuentaSheetEnCurso = false;
    }
  }

  Future<dynamic> _abrirCuentaSheet() {
    return showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.92),
      builder: (ctx) => MediaQuery(
        data: MediaQuery.of(ctx).copyWith(textScaler: MediaQuery.of(ctx).textScaler.clamp(maxScaleFactor: 1.0)),
        child: Container(
        decoration: const BoxDecoration(
          color: Color(0xFFF8FAFC),
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              Container(width: 44, height: 5, decoration: BoxDecoration(color: Colors.grey[300], borderRadius: BorderRadius.circular(3))),
              const SizedBox(height: 10),
              // Cabecera con avatar
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(2.5),
                      decoration: const BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(colors: [Color(0xFF3BA1DA), Color(0xFF15418A)], begin: Alignment.topLeft, end: Alignment.bottomRight),
                      ),
                      child: CircleAvatar(
                        radius: 22,
                        backgroundColor: Colors.white,
                        backgroundImage: (_avatarUrl != null && _avatarUrl!.isNotEmpty) ? NetworkImage(_avatarUrl!) : null,
                        child: (_avatarUrl == null || _avatarUrl!.isEmpty) ? const Icon(Icons.person_rounded, color: Color(0xFF15418A), size: 26) : null,
                      ),
                    ),
                    const SizedBox(width: 14),
                    const Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('Mi cuenta', style: TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: Color(0xFF15418A))),
                        SizedBox(height: 2),
                        Text('Gestiona tu perfil y anuncios', style: TextStyle(fontSize: 13, color: Colors.grey)),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: SingleChildScrollView(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  children: [
                    // "Mi perfil" es la pantalla del particular (fotos, bio). Para
                    // el profesional repite lo que ya hace "Mi panel", asi que no
                    // se le muestra, igual que en la web.
                    if (!_esProfesional)
                      _cuentaOpcion(icon: Icons.person_rounded, color: const Color(0xFF3BA1DA), title: 'Mi perfil', subtitle: 'Tus fotos y tu perfil', onTap: () {
                        Navigator.pop(context); setState(() => _selectedTab = 4); _navigateTo('https://zoomubik.com/mi-perfil/');
                      }),
                    if (_esProfesional)
                      _cuentaOpcion(
                        icon: Icons.dashboard_customize_outlined,
                        color: const Color(0xFF3BA1DA),
                        title: 'Mi panel',
                        subtitle: _soloIntencionProf ? 'Termina tu alta de profesional' : 'Edita tu ficha de profesional',
                        onTap: () {
                          Navigator.pop(context);
                          setState(() => _selectedTab = 2);
                          _navigateTo(_soloIntencionProf
                              ? 'https://zoomubik.com/profesionales/registro/'
                              : 'https://zoomubik.com/profesionales/mi-panel/');
                        },
                      ),
                    _cuentaOpcion(
                      icon: _esProfesional ? Icons.campaign_outlined : Icons.list_alt_rounded,
                      color: const Color(0xFF15418A),
                      title: _esProfesional ? 'Mi anuncio' : 'Mis anuncios',
                      subtitle: !_esProfesional
                          ? 'Gestiona tus publicaciones'
                          : _soloIntencionProf
                          ? 'Termina de rellenar tu ficha'
                          : (_estadoProfesional == 'activo'
                              ? 'Ve tu ficha pública'
                              : (_estadoProfesional == 'pausado'
                                  ? 'Ficha pausada'
                                  : (_estadoProfesional == 'rechazado'
                                      ? 'Ficha no aprobada'
                                      : 'Pendiente de aprobación'))),
                      onTap: () {
                        Navigator.pop(context);
                        setState(() => _selectedTab = 4);
                        // Sin ficha activa no hay pagina publica: al panel, o al
                        // formulario si todavia no la ha enviado.
                        _navigateTo(
                          !_esProfesional
                              ? 'https://zoomubik.com/mis-anuncios/'
                              : _soloIntencionProf
                                  ? 'https://zoomubik.com/profesionales/registro/'
                                  : ((_estadoProfesional == 'activo' && _fichaProfesionalUrl != null && _fichaProfesionalUrl!.isNotEmpty)
                                      ? _fichaProfesionalUrl!
                                      : 'https://zoomubik.com/profesionales/mi-panel/'),
                        );
                      },
                    ),
                    // 1.2.10: salida clara para quien se registro como profesional por
                    // error y aun no ha enviado la ficha.
                    if (_esProfesional && _soloIntencionProf)
                      _cuentaOpcion(icon: Icons.undo_rounded, color: const Color(0xFF5F6B7A), title: 'Volver a particular', subtitle: 'Cancela el alta de profesional', onTap: () {
                        Navigator.pop(context); setState(() => _selectedTab = 0); _navigateTo('https://zoomubik.com/?no_soy_profesional=1');
                      }),
                    // 1.2.13: con la aprobacion automatica, quien se registra por error queda
                    // activo al instante. La salida se queda SIEMPRE en el menu para cuentas con
                    // ficha (pendiente o activa): lleva al panel y abre el aviso de "Darse de baja
                    // como profesional" (?zm_salir_prof=1), que avisa de lo que se pierde.
                    if (_esProfesional && !_soloIntencionProf && (_estadoProfesional == 'activo' || _estadoProfesional == 'pendiente'))
                      _cuentaOpcion(icon: Icons.undo_rounded, color: const Color(0xFF5F6B7A), title: 'Volver a particular', subtitle: 'Deja de ser profesional', onTap: () {
                        Navigator.pop(context); setState(() => _selectedTab = 2); _navigateTo('https://zoomubik.com/profesionales/mi-panel/?zm_salir_prof=1');
                      }),
                    // Ofertas (solo particulares, igual que en la web): las del
                    // anuncio propio. Antes solo se llegaba por Mis anuncios y por
                    // la campanita/push.
                    if (!_esProfesional)
                      _cuentaOpcion(icon: Icons.local_offer_outlined, color: const Color(0xFF16A34A), title: 'Ofertas', subtitle: 'Las ofertas de tus anuncios', onTap: () {
                        Navigator.pop(context); setState(() => _selectedTab = 4); _navigateTo('https://zoomubik.com/mis-ofertas/');
                      }),
                    // 1.2.10: entrada para hacerse profesional desde cualquier cuenta de
                    // particular (el profesional ya tiene "Mi panel").
                    if (!_esProfesional)
                      _cuentaOpcion(icon: Icons.storefront_outlined, color: const Color(0xFF15418A), title: 'Soy profesional', subtitle: 'Directorio de profesionales', onTap: () {
                        Navigator.pop(context); setState(() => _selectedTab = 4); _navigateTo('https://zoomubik.com/profesionales/registro/');
                      }),
                    // Ajustes (antes "Mi cuenta"): privacidad, avisos, correo,
                    // contraseña y ELIMINAR CUENTA. Apple exige que el borrado sea
                    // accesible desde la propia app, y el profesional no llega por
                    // "Mi perfil" porque no lo ve.
                    _cuentaOpcion(icon: Icons.settings_outlined, color: const Color(0xFF5F6B7A), title: 'Ajustes', subtitle: 'Privacidad y contraseña', onTap: () {
                      Navigator.pop(context); setState(() => _selectedTab = 4); _navigateTo('https://zoomubik.com/ajustes/');
                    }),
                    _cuentaOpcion(icon: Icons.notifications_none_rounded, color: const Color(0xFFFF9500), title: 'Notificaciones', subtitle: 'Tus avisos', badge: _notifCount, onTap: () {
                      Navigator.pop(context); setState(() { _selectedTab = 5; _notifCount = 0; }); _navigateTo('https://zoomubik.com/notificaciones/');
                    }),
                    _cuentaOpcion(icon: Icons.star_outline_rounded, color: const Color(0xFFF5B301), title: 'Valóranos', subtitle: 'Danos tu opinión', onTap: () async {
                      Navigator.pop(context);
                      try {
                        await InAppReview.instance.openStoreListing(appStoreId: '6760907092');
                      } catch (e) {
                        debugPrint('[valoranos] fallo: $e');
                      }
                    }),
                    const SizedBox(height: 2),
                    _cuentaOpcion(icon: Icons.logout_rounded, color: const Color(0xFFFF3B30), title: 'Cerrar sesión', danger: true, onTap: () {
                      Navigator.pop(context);
                      _cerrarSesionInmediato();
                    }),
                  ],
                ),
              ),
                ),
              ),
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
      ),
    );
  }

  Widget _cuentaOpcion({required IconData icon, required Color color, required String title, String? subtitle, required VoidCallback onTap, bool danger = false, int badge = 0}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            child: Row(
              children: [
                Container(
                  width: 38, height: 38,
                  decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(12)),
                  child: Icon(icon, color: color, size: 22),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: danger ? const Color(0xFFFF3B30) : const Color(0xFF1A2942))),
                      if (subtitle != null) ...[
                        const SizedBox(height: 2),
                        Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, color: Colors.grey[500])),
                      ],
                    ],
                  ),
                ),
                if (badge > 0)
                  Container(
                    margin: const EdgeInsets.only(right: 8),
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(color: const Color(0xFFFF3B30), borderRadius: BorderRadius.circular(12)),
                    child: Text(badge > 99 ? '99+' : '$badge', style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                  ),
                Icon(Icons.chevron_right_rounded, color: danger ? const Color(0xFFFF3B30) : Colors.grey[400]),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ==================== PUSH ====================

  // Abre el destino de una notificación. Si el WebView aún no existe, lo deja
  // pendiente para cargarlo en onWebViewCreated. Si no hay URL, va a mensajes.
  void _abrirDesdeNotificacion(String? url) {
    final destino = (url != null && url.isNotEmpty)
        ? url
        : 'https://zoomubik.com/mensajes-privados/';
    if (_controller != null) {
      _controller!.loadUrl(urlRequest: URLRequest(url: WebUri(destino)));
    } else {
      _pendingNotifUrl = destino;
    }
  }

  Future<void> _initPushNotifications() async {
    // 1) Notificaciones locales (Android): canal de importancia alta + tap.
    try {
      await _initLocalNotif(onTap: (NotificationResponse resp) {
        _abrirDesdeNotificacion(resp.payload);
      });
      // Android 13+: pedir permiso de notificaciones.
      await _localNotif
          .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
          ?.requestNotificationsPermission();
    } catch (e) {
      debugPrint("[FCM] init local notif fallo: $e");
    }

    // 2) FCM.
    final FirebaseMessaging messaging;
    try {
      messaging = FirebaseMessaging.instance;
      await messaging.requestPermission(alert: true, badge: true, sound: true);
      _marcarPermisosNotifListos();
      final fcm = await messaging.getToken();
      if (fcm != null) _fcmToken = fcm;
      messaging.onTokenRefresh.listen((t) { _fcmToken = t; _checkAndSendToken(); });
    } catch (e) {
      debugPrint("[FCM] init fallo: $e");
      _marcarPermisosNotifListos();
      return;
    }

    FirebaseMessaging.onMessage.listen((RemoteMessage message) {
      final type = message.data['type'] ?? '';
      final url  = message.data['url']  ?? '';
      if ((type == 'nuevo_anuncio' || type == 'nuevo_mensaje') && url.isNotEmpty && _controller != null) {
        _showInAppNotificationBanner(
          // Android recibe el push DATA-ONLY (sin bloque "notification"), asi que el
          // texto viene en data.title / data.body. iOS sigue trayendo notification.
          title: (message.data['title'] ?? message.notification?.title ?? (type == 'nuevo_mensaje' ? 'Nuevo mensaje' : '¡Nuevo anuncio!')).toString(),
          body:  (message.data['body']  ?? message.notification?.body  ?? '').toString(),
          onTap: () => _controller!.loadUrl(urlRequest: URLRequest(url: WebUri(url))),
        );
      }
      // Refrescar contador si llega un mensaje
      if (type == 'nuevo_mensaje' && _lastUserId > 0) {
        _fetchUnreadCount(_lastUserId);
      }
      if (_lastUserId > 0) {
        _fetchNotifCount(_lastUserId);
      }
    });

    // Tap sobre la notificación con la app en segundo plano.
    // iOS: la pinta el sistema, el tap llega aquí. Android: la pinta
    // flutter_local_notifications, el tap llega por onTap (arriba); esto
    // cubre por si alguna llegara con bloque "notification".
    FirebaseMessaging.onMessageOpenedApp.listen((RemoteMessage message) {
      _abrirDesdeNotificacion(message.data['url']?.toString());
    });

    // El destino de una notificación que abrió la app se gestiona en onWebViewCreated
    // (carga directa, sin pasar por Inicio ni saltos).
  }

  void _showInAppNotificationBanner({required String title, required String body, required VoidCallback onTap}) {
    final ctx = context;
    final overlay = Overlay.of(ctx);
    late OverlayEntry entry;
    entry = OverlayEntry(
      builder: (_) => Positioned(
        top: MediaQuery.of(ctx).padding.top + 10, left: 16, right: 16,
        child: Material(
          elevation: 8, borderRadius: BorderRadius.circular(12),
          child: InkWell(
            onTap: () { onTap(); entry.remove(); },
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white, borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFF3BA1DA), width: 1.5),
              ),
              child: Row(children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: Image.asset('assets/logo.png', width: 30, height: 30, fit: BoxFit.contain),
                ),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF15418A))),
                  const SizedBox(height: 2),
                  Text(body, style: const TextStyle(fontSize: 12, color: Colors.grey), maxLines: 2, overflow: TextOverflow.ellipsis),
                ])),
                IconButton(icon: const Icon(Icons.close, size: 18, color: Colors.grey), onPressed: () => entry.remove()),
              ]),
            ),
          ),
        ),
      ),
    );
    overlay.insert(entry);
    Future.delayed(const Duration(seconds: 5), () { if (entry.mounted) entry.remove(); });
  }

  // Logout MANUAL e inmediato: limpia el estado al instante (sin esperar al timer)
  // y navega a la página de logout para cerrar la sesión en el servidor.
  Future<void> _cerrarSesionInmediato() async {
    final oldId = _lastUserId;
    _lastUserId = 0;
    _zeroStrikes = 0;
    if (mounted) setState(() { _avatarUrl = null; _unreadCount = 0; _notifCount = 0; _esProfesional = false; _estadoProfesional = ''; _soloIntencionProf = false; });
    if (_fcmToken != null && oldId > 0) {
      _removeTokenFromServer(oldId, _fcmToken!);
      _tokenSentForUser = 0;
      try { await FirebaseMessaging.instance.deleteToken(); } catch (_) {}
      _fcmToken = null;
    }
    await _borrarRespaldoCookies();
    _navigateTo('https://zoomubik.com/logout/');
  }

  // Comprueba si hay conexión real a internet (no solo WiFi conectado).
  Future<bool> _hayConexion() async {
    try {
      final result = await InternetAddress.lookup('zoomubik.com')
          .timeout(const Duration(seconds: 4));
      return result.isNotEmpty && result[0].rawAddress.isNotEmpty;
    } on SocketException catch (_) {
      return false;
    } catch (_) {
      return false;
    }
  }

  Future<void> _checkAndSendToken() async {
    // No comprobar mientras la página está cargando: el JS fetch devuelve 0
    // durante transiciones de página y acumula falsos strikes de logout.
    if (_isLoading) return;
    try {
      final userId = await _getUserIdViaAjax();

      // Comprobación no concluyente (timeout/red): mantener el estado actual, NO desloguear.
      if (userId == null) return;

      // Logout: solo si el servidor confirma 0, y exigiendo varias veces seguidas
      // para no echar al usuario por un fallo puntual.
      if (userId == 0) {
        if (_lastUserId > 0) {
          _zeroStrikes++;
          // Al primer cero, intentar RESTAURAR las cookies guardadas: puede que el
          // WebView las haya limpiado (Android libera memoria) y la sesión siga viva
          // en el servidor. Si se recupera, no desloguea.
          if (_zeroStrikes == 1) {
            await _restoreCookies();
            return;
          }
          if (_zeroStrikes < 5) return;  // 5 ceros × 5s = 25s de confirmación antes de desloguear
          final oldId = _lastUserId;
          _lastUserId = 0;
          _zeroStrikes = 0;
          // La sesion guardada ya no es valida en el servidor: no volver a
          // restaurarla en el proximo arranque (dejaria una cookie caducada que
          // puede tapar a la buena cuando el usuario vuelva a entrar).
          await _borrarRespaldoCookies();
          if (mounted) setState(() { _avatarUrl = null; _unreadCount = 0; _notifCount = 0; _esProfesional = false; _estadoProfesional = ''; _soloIntencionProf = false; });
          // Recargar la página tras detectar logout para que el modal de login
          // tenga un nonce fresco y no dé "usuario o contraseña incorrecta".
          _controller?.reload();
          if (_fcmToken != null) {
            await _removeTokenFromServer(oldId, _fcmToken!);
            _tokenSentForUser = 0;
            await FirebaseMessaging.instance.deleteToken();
            _fcmToken = null;
          }
        }
        return;
      }

      // userId > 0 → logueado: reseteamos el contador de ceros.
      _zeroStrikes = 0;

      // Login nuevo o cambio de usuario → avatar y contadores YA, sin esperar al token
      if (userId != _lastUserId) {
        _lastUserId = userId;
        _fetchUserAvatar(userId);   // sin await: aparece en cuanto responde
        _fetchEsProfesional(userId);   // sin await: la barra se adapta en cuanto responde
      }
      if (_lastUserId > 0) {
        _fetchUnreadCount(_lastUserId);
        _fetchNotifCount(_lastUserId);
      }

      // El token FCM se gestiona en segundo plano, sin bloquear nada visual
      if (_lastUserId > 0) {
        _fcmToken ??= await FirebaseMessaging.instance.getToken();
        if (_fcmToken != null && _tokenSentForUser != _lastUserId) {
          _sendTokenViaHttp(_lastUserId, _fcmToken!);
        }
      }
    } catch (e) {}
  }

  Future<void> _fetchUnreadCount(int userId) async {
    try {
      final response = await http.get(
        Uri.parse("https://www.zoomubik.com/wp-json/zoomubik/v1/unread-count?user_id=$userId"),
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final count = data['unread_count'] as int? ?? 0;
        if (mounted && count != _unreadCount) {
          setState(() => _unreadCount = count);
        }
      }
    } catch (e) {}
  }

  Future<void> _fetchNotifCount(int userId) async {
    try {
      final response = await http.get(
        Uri.parse("https://www.zoomubik.com/wp-json/zoomubik/v1/notif-unread-count?user_id=$userId"),
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final count = data['notif_unread'] as int? ?? 0;
        if (mounted && count != _notifCount) {
          setState(() => _notifCount = count);
        }
      }
    } catch (e) {}
  }

  Future<void> _fetchUserAvatar(int userId) async {
    try {
      // Cache-busting: aunque el servidor ya manda nocache_headers(),
      // cualquier caché intermedia entre el móvil y el servidor (red del
      // operador, DNS/proxy, etc.) podría seguir sirviendo una respuesta
      // vieja para la MISMA url exacta. Al variar la query en cada llamada,
      // ninguna caché por el camino puede devolver una copia guardada.
      final cacheBuster = DateTime.now().millisecondsSinceEpoch;
      final response = await http.get(
        Uri.parse("https://www.zoomubik.com/wp-json/zoomubik/v1/user-avatar?user_id=$userId&_=$cacheBuster"),
        headers: {'Cache-Control': 'no-cache'},
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final url = data['avatar_url'] as String?;
        if (url != null && url.isNotEmpty && mounted) {
          // Aunque el servidor devuelva la misma URL que antes (p. ej. si se
          // edita la foto en el mismo archivo en vez de subir uno nuevo),
          // Flutter cachea la IMAGEN por esa URL exacta. Añadir un sello
          // distinto en cada fetch evita que NetworkImage sirva una copia
          // vieja de su propia caché de imágenes.
          final urlFresca = url.contains('?') ? '$url&_cb=$cacheBuster' : '$url?_cb=$cacheBuster';
          setState(() => _avatarUrl = urlFresca);
        }
      }
    } catch (e) {}
  }

  Future<void> _fetchEsProfesional(int userId, {bool recargarSiCambia = false}) async {
    try {
      // 1.2.12: parametro 't' y cabeceras no-cache para que ninguna cache (servidor,
      // CDN o cliente) devuelva un estado antiguo de la cuenta.
      final response = await http.get(
        Uri.parse("https://www.zoomubik.com/wp-json/zoomubik/v1/is-professional?user_id=$userId&t=${DateTime.now().millisecondsSinceEpoch}"),
        headers: const {'Cache-Control': 'no-cache', 'Pragma': 'no-cache'},
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final activo = data['activo'] as bool? ?? false;
        final url = data['ficha_url'] as String?;
        // 'es_profesional' y 'estado' los anade la version nueva del plugin. El
        // ?? deja la app funcionando contra un servidor antiguo, que solo manda
        // 'activo'.
        final esProf = data['es_profesional'] as bool? ?? activo;
        final estado = data['estado'] as String? ?? (activo ? 'activo' : '');
        // Registrado como profesional pero sin ficha enviada todavia.
        final soloIntencion = data['solo_intencion'] as bool? ?? false;
        if (mounted) {
          final cambio = _esProfesional != esProf || _estadoProfesional != estado || _soloIntencionProf != soloIntencion;
          setState(() {
            _esProfesional = esProf;
            _estadoProfesional = estado;
            _soloIntencionProf = soloIntencion;
            _fichaProfesionalUrl = url;
          });
          // La cuenta cambio fuera de la app (p. ej. se paso a particular desde el
          // navegador): la pagina cargada en el WebView sigue mostrando la barra
          // amarilla antigua, asi que se recarga.
          if (cambio && recargarSiCambia && _controller != null && _currentUrl.isNotEmpty) {
            _controller!.loadUrl(urlRequest: URLRequest(url: WebUri(_currentUrl)));
          }
        }
      }
    } catch (e) {}
  }

  Future<void> _removeTokenFromServer(int userId, String token) async {
    try {
      await http.post(Uri.parse("https://www.zoomubik.com/wp-json/zoomubik/v1/remove-fcm-token"),
        headers: {"Content-Type": "application/json"},
        body: jsonEncode({"user_id": userId, "token": token}),
      ).timeout(const Duration(seconds: 10));
    } catch (e) {}
  }

  // Devuelve: >0 logueado, 0 confirmado deslogueado, null = no se pudo comprobar.
  // Usa fetch() DESDE el WebView con credentials:'include' para que el navegador
  // envie TODAS las cookies (incluidas httpOnly) sin depender del CookieManager.
  Future<int?> _getUserIdViaAjax() async {
    if (_controller != null) {
      try {
        final result = await _controller!.evaluateJavascript(source:
          "(async function() {"
          "  try {"
          "    const r = await fetch('/wp-admin/admin-ajax.php', {"
          "      method: 'POST', credentials: 'include',"
          "      headers: {'Content-Type': 'application/x-www-form-urlencoded'},"
          "      body: 'action=get_current_user_id'"
          "    });"
          "    const d = await r.json();"
          "    return d && d.data ? (parseInt(d.data.user_id) || 0) : 0;"
          "  } catch(e) { return null; }"
          "})()"
        ).timeout(const Duration(seconds: 10));
        if (result != null) {
          final uid = result is int ? result : int.tryParse(result.toString());
          if (uid != null) return uid;
        }
      } catch (_) {}
    }
    // Fallback HTTP desde Dart (puede tardar en sincronizarse en Android)
    try {
      final cookies = await CookieManager.instance().getCookies(url: WebUri("https://zoomubik.com"));
      final cookieHeader = cookies.map((c) => "${c.name}=${c.value}").join("; ");
      if (cookieHeader.isEmpty) return null;
      final response = await http.post(
        Uri.parse("https://zoomubik.com/wp-admin/admin-ajax.php"),
        headers: {"Content-Type": "application/x-www-form-urlencoded", "Cookie": cookieHeader},
        body: {"action": "get_current_user_id"},
      ).timeout(const Duration(seconds: 8));
      if (response.statusCode != 200) return null;
      final data = jsonDecode(response.body);
      final uid = data["data"]?["user_id"];
      if (uid is int) return uid;
      if (uid is String) return int.tryParse(uid) ?? 0;
      return 0;
    } catch (e) {
      return null;
    }
  }

  // Guarda el token FCM en el servidor.
  //
  // IMPORTANTE: el endpoint saca el user_id de get_current_user_id(), es decir
  // de la cookie de sesion de WordPress. Un http.post desde Dart viaja SIN
  // cookies, asi que siempre devolvia 401 "no autenticado" y el token no se
  // guardaba nunca. Por eso hacemos el POST DESDE el WebView con
  // credentials:'include', igual que en _getUserIdViaAjax: asi van todas las
  // cookies (incluidas httpOnly) y el servidor reconoce al usuario.
  //
  // Se usa admin-ajax.php y no la ruta REST porque la REST API de WordPress
  // exige ademas la cabecera X-WP-Nonce para aceptar la cookie; admin-ajax
  // reconoce la sesion sin nonce.
  Future<void> _sendTokenViaHttp(int userId, String token) async {
    if (_controller == null) return;
    try {
      // callAsyncJavaScript SI espera la promesa y devuelve el valor resuelto en
      // res.value. Con evaluateJavascript, una funcion async devolvia la Promise
      // sin resolver: en Android se serializaba como {} y el status caia siempre
      // a -1 aunque el fetch hubiese funcionado (falso negativo). Eso hacia que
      // _tokenSentForUser no se marcase nunca y se reintentase cada 20 segundos.
      final res = await _controller!.callAsyncJavaScript(
        functionBody: """
          try {
            const b = new URLSearchParams();
            b.append('action', 'zmoriginal_save_fcm_token');
            b.append('token', token);
            const r = await fetch('/wp-admin/admin-ajax.php', {
              method: 'POST', credentials: 'include',
              headers: {'Content-Type': 'application/x-www-form-urlencoded'},
              body: b.toString()
            });
            return r.status;
          } catch(e) { return -1; }
        """,
        arguments: {'token': token},
      ).timeout(const Duration(seconds: 10));

      final value = res?.value;
      final status = value is int ? value : int.tryParse('$value') ?? -1;
      if (status == 200) {
        _tokenSentForUser = userId;
      } else {
        debugPrint("[FCM] save-fcm-token fallo, status=$status");
      }
    } catch (e) {
      debugPrint("[FCM] save-fcm-token excepcion: $e");
    }
  }

  // Respaldo de la sesion de WordPress en disco, por si el WebView pierde sus
  // cookies (iOS descarta las cookies "de sesion" al cerrar la app; Android
  // puede perderlas si el sistema mata el proceso antes de escribirlas).
  //
  // Reglas para no estropear una sesion buena:
  //  - Solo se restaura si el WebView NO tiene ya una cookie de login.
  //  - Se restaura con el MISMO dominio y ruta que tenia la original. Antes, si
  //    el dominio no se conocia (Android) se forzaba ".zoomubik.com": eso creaba
  //    una segunda cookie con el mismo nombre que la de WordPress. Si estaba
  //    caducada, el navegador la enviaba primero y el servidor veia al usuario
  //    como NO logueado aunque acabase de entrar. Ademas la limpieza previa al
  //    login no la borraba, asi que se quedaba ahi para siempre.
  //  - No se restauran cookies ya caducadas.
  static const _kCookieNames = ['wordpress', 'wp-', 'wp_'];
  static bool _esCookieWp(String n) => _kCookieNames.any((p) => n.startsWith(p));

  Future<void> _restoreCookies() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _migrarCookiesAntiguas(prefs);
      final saved = prefs.getString("wp_cookies");
      if (saved == null) return;
      final actuales = await CookieManager.instance().getCookies(url: WebUri("https://zoomubik.com"));
      if (actuales.any((c) => c.name.startsWith("wordpress_logged_in"))) return;
      final ahora = DateTime.now().millisecondsSinceEpoch;
      final List cookies = jsonDecode(saved);
      for (final c in cookies) {
        final name = c["name"];
        if (name is! String || !_esCookieWp(name)) continue;
        final exp = c["expiresDate"];
        if (exp is int && exp <= ahora) continue;
        await CookieManager.instance().setCookie(
          url: WebUri("https://zoomubik.com"),
          name: name, value: c["value"] ?? "",
          path: c["path"] ?? "/",
          domain: c["domain"],
          isHttpOnly: c["isHttpOnly"] ?? false,
          isSecure: c["isSecure"] ?? false,
          expiresDate: exp is int ? exp : null,
        );
      }
    } catch (_) {}
  }

  // Una sola vez: borra las copias ".zoomubik.com" que creaban las versiones
  // anteriores de la app. Si la sesion era buena, _restoreCookies() la vuelve a
  // poner justo despues (ya con el dominio correcto), asi que nadie pierde la sesion.
  Future<void> _migrarCookiesAntiguas(SharedPreferences prefs) async {
    if (prefs.getBool("cookies_migradas_v2") == true) return;
    try {
      await CookieManager.instance().deleteCookies(url: WebUri("https://zoomubik.com"), domain: ".zoomubik.com");
    } catch (_) {}
    await prefs.setBool("cookies_migradas_v2", true);
  }

  Future<void> _saveCookies() async {
    try {
      final cookies = await CookieManager.instance().getCookies(url: WebUri("https://zoomubik.com"));
      if (cookies.isEmpty) return;
      // Solo guardamos si hay sesión iniciada, para no machacar las cookies buenas con unas de "deslogueado".
      final loggedIn = cookies.any((c) => c.name.startsWith("wordpress_logged_in"));
      if (!loggedIn) return;
      final prefs = await SharedPreferences.getInstance();
      final data = cookies.where((c) => _esCookieWp(c.name)).map((c) => {
        "name": c.name, "value": c.value, "domain": c.domain, "path": c.path,
        "isHttpOnly": c.isHttpOnly, "isSecure": c.isSecure,
        "expiresDate": c.expiresDate,
      }).toList();
      await prefs.setString("wp_cookies", jsonEncode(data));
    } catch (_) {}
  }

  Future<void> _borrarRespaldoCookies() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove("wp_cookies");
    } catch (_) {}
  }

  // Limpieza completa antes de iniciar sesion: cookies del WebView (con y sin
  // dominio explicito, en zoomubik.com y www) y el respaldo en disco.
  Future<void> _borrarCookiesSesion() async {
    await _borrarRespaldoCookies();
    final cm = CookieManager.instance();
    for (final u in ["https://zoomubik.com", "https://www.zoomubik.com"]) {
      try { await cm.deleteCookies(url: WebUri(u)); } catch (_) {}
    }
    for (final d in [".zoomubik.com", "zoomubik.com", "www.zoomubik.com", ".www.zoomubik.com"]) {
      try { await cm.deleteCookies(url: WebUri("https://zoomubik.com"), domain: d); } catch (_) {}
    }
  }

  Future<void> _hideAppBanners(InAppWebViewController controller) async {
    // En Android ocultamos el botón de Sign in with Apple (no disponible en Android)
    final appleHide = Platform.isAndroid
        ? "a[href*='appleid.apple.com'] { display: none !important; }"
        : "";

    await controller.evaluateJavascript(source: """
      (function() {
        var style = document.createElement('style');
        style.innerHTML = `
          .app-promotion-content, .app-promotion-banner,
          .cky-consent-container, .cky-consent-bar { display: none !important; }
          #header-registro-btn { display: none !important; }
          .header-search-wrap { padding-right: 52px !important; }
          .mobile-footer-sticky { display: none !important; visibility: hidden !important; }
          #ast-scroll-top, body #ast-scroll-top.ast-scroll-top { bottom: 8px !important; right: 12px !important; }
          $appleHide
        `;
        document.head.appendChild(style);
        var sticky = document.querySelector('.mobile-footer-sticky');
        if (sticky) { sticky.style.display = 'none'; sticky.style.visibility = 'hidden'; }
      })();
    """);
  }

  void _monitorUserChanges() {
    if (_monitorActive) return;
    _monitorActive = true;
    _monitorLoop();
  }

  void _monitorLoop() {
    Future.delayed(const Duration(seconds: 20), () {
      if (!mounted) { _monitorActive = false; return; }
      // Solo trabajamos si la app está en primer plano.
      if (_appActive) {
        _checkAndSendToken();
        // Guardar cookies periódicamente: mantiene el respaldo en disco siempre fresco,
        // para que _restoreCookies() pueda recuperar la sesión si el WebView las limpia.
        if (_lastUserId > 0) _saveCookies();
      }
      _monitorLoop();
    });
  }

  // ==================== BOTÓN ATRÁS (Android) ====================

  // Atrás = volver en el historial de la web. Solo se sale de la app
  // cuando ya no hay a dónde volver y se pulsa dos veces seguidas.
  Future<void> _manejarAtras() async {
    if (_controller != null) {
      try {
        if (await _controller!.canGoBack()) {
          _controller!.goBack();
          return;
        }
      } catch (_) {}
    }
    final ahora = DateTime.now();
    if (_lastBackPress == null ||
        ahora.difference(_lastBackPress!) > const Duration(seconds: 2)) {
      _lastBackPress = ahora;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Pulsa otra vez para salir'),
            duration: Duration(seconds: 2),
            behavior: SnackBarBehavior.floating,
          ),
        );
      }
      return;
    }
    SystemNavigator.pop();
  }

  // ==================== BUILD ====================

  @override
  Widget build(BuildContext context) {
    final topInset = MediaQuery.of(context).padding.top;

    return PopScope(
      canPop: false,
      onPopInvoked: (didPop) async {
        if (didPop) return;
        await _manejarAtras();
      },
      child: Scaffold(
      key: _scaffoldKey,
      backgroundColor: Colors.white,
      endDrawer: _buildDrawerContent(context),
      endDrawerEnableOpenDragGesture: false,
      onEndDrawerChanged: (isOpen) {
        if (!isOpen && _controller != null) {
          if (_navigatedFromDrawer) { _navigatedFromDrawer = false; } else { _controller!.reload(); }
        }
      },
      bottomNavigationBar: _buildBottomNav(),
      body: Column(
        children: [
          SizedBox(height: topInset),
          Expanded(
            child: Stack(
              children: [
                InAppWebView(
                  initialUrlRequest: URLRequest(url: WebUri("about:blank")),
                  pullToRefreshController: _pullToRefreshController,
                  // Inyección CSS al inicio para evitar parpadeo del footer web
                  initialUserScripts: UnmodifiableListView([
                    UserScript(
                      source: """
                        (function() {
                          var style = document.createElement('style');
                          style.innerHTML = '$kHideWebFooterCSS';
                          var head = document.head || document.documentElement;
                          head.appendChild(style);
                        })();
                      """,
                      injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
                    ),
                  ]),
                  initialSettings: InAppWebViewSettings(
                    javaScriptEnabled: true, domStorageEnabled: true, databaseEnabled: true,
                    cacheEnabled: true, useHybridComposition: true, hardwareAcceleration: true,
                    userAgent: "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36 ZoomubikApp/1.2.9",
                    // Cookies de sesión en Android: necesario para que la cookie de login
                    // (incluida la que se crea por AJAX) se acepte y persista en el WebView.
                    thirdPartyCookiesEnabled: true,
                    // Cookies de sesión en iOS: el WebView usa el almacén compartido en
                    // tiempo real (login y avatar instantáneos, sin el retardo del método antiguo).
                    sharedCookiesEnabled: true,
                    // Camara desde el WebView (Android): sin estos ajustes, la captura
                    // de foto se abre pero el archivo no vuelve al <input type=file>.
                    allowFileAccess: true,
                    allowContentAccess: true,
                    mediaPlaybackRequiresUserGesture: false,
                    iframeAllow: "camera; microphone",
                    iframeAllowFullscreen: true,
                    // Necesario para interceptar tel:, mailto:, whatsapp: y sms:
                    useShouldOverrideUrlLoading: true,
                  ),
                  shouldOverrideUrlLoading: (controller, navigationAction) async {
                    final uri = navigationAction.request.url;
                    final scheme = uri?.scheme.toLowerCase() ?? '';
                    if (uri != null &&
                        const ['tel', 'mailto', 'whatsapp', 'sms'].contains(scheme)) {
                      try {
                        await launchUrl(Uri.parse(uri.toString()),
                            mode: LaunchMode.externalApplication);
                      } catch (e) {
                        debugPrint('[externo] no se pudo abrir $uri: $e');
                      }
                      return NavigationActionPolicy.CANCEL;
                    }
                    return NavigationActionPolicy.ALLOW;
                  },
                  onPermissionRequest: (controller, request) async {
                    // Concede a la web los permisos que solicita (camara/microfono).
                    // El permiso del SISTEMA (Android) lo declara el manifest; aqui
                    // solo autorizamos a la pagina web dentro del WebView.
                    return PermissionResponse(
                      resources: request.resources,
                      action: PermissionResponseAction.GRANT,
                    );
                  },
                  onWebViewCreated: (controller) async {
                    _controller = controller;
                    // Canal haptico: el mapa (JS) llama a
                    // window.flutter_inappwebview.callHandler('haptic', ms)
                    controller.addJavaScriptHandler(
                      handlerName: 'haptic',
                      callback: (args) {
                        int ms = 16;
                        if (args.isNotEmpty) {
                          final v = args[0];
                          if (v is int) {
                            ms = v;
                          } else if (v is double) {
                            ms = v.round();
                          } else if (v is String) {
                            ms = int.tryParse(v) ?? 16;
                          }
                        }
                        if (Platform.isIOS) {
                          // iOS: Taptic Engine (fino). Suave al caer, medio en directo.
                          if (ms >= 25) {
                            HapticFeedback.mediumImpact();
                          } else {
                            HapticFeedback.lightImpact();
                          }
                        } else {
                          // Android: el mapa pide 12-28 ms (pensado para el Taptic de
                          // iOS), pero el motor de un Android tarda en arrancar y por
                          // debajo de ~30 ms NO se nota. Se suben a un minimo perceptible
                          // y con amplitud alta. Ademas cada Vibration.vibrate() cancela
                          // la anterior, asi que se limita a un pulso cada 90 ms: en la
                          // cascada de marcadores (uno cada 50 ms) acabaria en un zumbido
                          // continuo o en nada.
                          final ahora = DateTime.now();
                          if (ahora.difference(_ultimaVibracion).inMilliseconds >= 90) {
                            _ultimaVibracion = ahora;
                            final fuerte = ms >= 25; // anuncio nuevo en directo
                            // Marcador que cae: pulso corto y SUAVE (amplitud baja).
                            // Anuncio nuevo en directo: algo mas largo y fuerte.
                            Vibration.vibrate(
                              duration: fuerte ? 45 : 30,
                              amplitude: fuerte ? 200 : 90,
                            );
                          }
                        }
                      },
                    );
                    // Camara para la app: la web llama a
                    //   window.flutter_inappwebview.callHandler('abrirCamara', 'image'|'video')
                    // Abrimos la camara nativa con image_picker y devolvemos el archivo
                    // como data URL (base64) para que el JS lo convierta en File y lo
                    // suba por su flujo normal. Resuelve que el WebView de Android no
                    // devuelve la captura al <input type=file>.
                    controller.addJavaScriptHandler(
                      handlerName: 'abrirCamara',
                      callback: (args) async {
                        final tipo = (args.isNotEmpty ? '${args[0]}' : 'image');
                        final esVideo = tipo == 'video';
                        _esperandoMedia = true;
                        try {
                          final picker = ImagePicker();
                          final XFile? x = esVideo
                              ? await picker.pickVideo(source: ImageSource.camera)
                              : await picker.pickImage(
                                  source: ImageSource.camera,
                                  imageQuality: 85,
                                  maxWidth: 1920,
                                );
                          if (x == null) return {'ok': false, 'cancel': true};
                          final bytes = await x.readAsBytes();
                          final b64 = base64Encode(bytes);
                          final mime = esVideo ? 'video/mp4' : 'image/jpeg';
                          final nombre = x.name.isNotEmpty
                              ? x.name
                              : (esVideo ? 'video.mp4' : 'foto.jpg');
                          return {
                            'ok': true,
                            'dataUrl': 'data:$mime;base64,$b64',
                            'name': nombre,
                            'mime': mime,
                          };
                        } catch (e) {
                          debugPrint('[abrirCamara] fallo: $e');
                          return {'ok': false, 'error': e.toString()};
                        } finally {
                          _esperandoMedia = false;
                        }
                      },
                    );
                    // Galeria para la app: la web llama a
                    //   window.flutter_inappwebview.callHandler('abrirGaleria', 'image'|'video')
                    // Usa el Photo Picker de Android (sin permisos READ_MEDIA_*).
                    // Devuelve una lista de data URLs en 'files' para que el JS las
                    // convierta en File y las suba por su flujo normal.
                    controller.addJavaScriptHandler(
                      handlerName: 'abrirGaleria',
                      callback: (args) async {
                        final tipo = (args.isNotEmpty ? '${args[0]}' : 'image');
                        final esVideo = tipo == 'video';
                        _esperandoMedia = true;
                        try {
                          final picker = ImagePicker();
                          final List<XFile> seleccion = [];
                          if (esVideo) {
                            final v = await picker.pickVideo(source: ImageSource.gallery);
                            if (v != null) seleccion.add(v);
                          } else {
                            seleccion.addAll(await picker.pickMultiImage(
                              imageQuality: 85,
                              maxWidth: 1920,
                              limit: 10,
                            ));
                          }
                          if (seleccion.isEmpty) return {'ok': false, 'cancel': true};

                          final List<Map<String, String>> archivos = [];
                          for (final x in seleccion) {
                            final bytes = await x.readAsBytes();
                            final mime = esVideo ? 'video/mp4' : 'image/jpeg';
                            archivos.add({
                              'dataUrl': 'data:$mime;base64,${base64Encode(bytes)}',
                              'name': x.name.isNotEmpty
                                  ? x.name
                                  : (esVideo ? 'video.mp4' : 'foto.jpg'),
                              'mime': mime,
                            });
                          }
                          return {'ok': true, 'files': archivos};
                        } catch (e) {
                          debugPrint('[abrirGaleria] fallo: $e');
                          return {'ok': false, 'error': e.toString()};
                        } finally {
                          _esperandoMedia = false;
                        }
                      },
                    );
                    // Valoración de la app: la web llama a
                    //   window.flutter_inappwebview.callHandler('pedirValoracionApp')
                    // tras detectar una conversación activa (4+ mensajes por lado).
                    // requestReview() no devuelve si el usuario valoró ni con
                    // cuántas estrellas (así lo definen Apple/Google) — solo
                    // intentamos mostrarlo; el sistema decide si lo hace de verdad.
                    controller.addJavaScriptHandler(
                      handlerName: 'pedirValoracionApp',
                      callback: (args) async {
                        try {
                          final inAppReview = InAppReview.instance;
                          if (await inAppReview.isAvailable()) {
                            await inAppReview.requestReview();
                          }
                          return {'ok': true};
                        } catch (e) {
                          debugPrint('[pedirValoracionApp] fallo: $e');
                          return {'ok': false, 'error': e.toString()};
                        }
                      },
                    );
                    await _restoreCookies();
                    // Si la app se abrió tocando una notificación, ir directo a su destino
                    // (evita cargar Inicio y saltar después a la notificación).
                    String startUrl = "https://zoomubik.com";
                    try {
                      // (a) tap dejado pendiente antes de existir el WebView
                      if (_pendingNotifUrl != null && _pendingNotifUrl!.isNotEmpty) {
                        startUrl = _pendingNotifUrl!;
                        _pendingNotifUrl = null;
                      } else {
                        // (b) Android app cerrada: tap sobre notificación local
                        final launch = await _localNotif.getNotificationAppLaunchDetails();
                        final lpayload = launch?.notificationResponse?.payload ?? '';
                        if (launch?.didNotificationLaunchApp == true && lpayload.isNotEmpty) {
                          startUrl = lpayload;
                        } else {
                          // (c) iOS app cerrada: tap sobre notificación del sistema
                          final initial = await FirebaseMessaging.instance.getInitialMessage();
                          final nurl = initial?.data['url'] ?? '';
                          if (nurl is String && nurl.isNotEmpty) startUrl = nurl;
                        }
                      }
                    } catch (_) {}
                    await controller.loadUrl(urlRequest: URLRequest(url: WebUri(startUrl)));
                  },
                  onLoadStart: (controller, url) async {
                    if (url != null && url.toString() == "about:blank") return;
                    if (mounted) setState(() => _isLoading = true);
                    // Comprobar conectividad real: si no hay internet, mostrar pantalla offline
                    // (el WebView no da error si la página está cacheada).
                    final hayInternet = await _hayConexion();
                    if (!hayInternet && mounted) {
                      setState(() { _isOffline = true; _isLoading = false; });
                      _pullToRefreshController?.endRefreshing();
                      return;
                    }
                    // Seguridad: si por lo que sea no llega onLoadStop, ocultamos la rueda a los 15s.
                    Future.delayed(const Duration(seconds: 15), () {
                      if (mounted && _isLoading) setState(() => _isLoading = false);
                    });
                  },
                  onLoadStop: (controller, url) async {
                    if (url != null && url.toString() == "about:blank") return;
                    _pullToRefreshController?.endRefreshing();
                    if (url != null) {
                      final nuevaUrl = url.toString();
                      // Refrescar el avatar en CADA carga de página completada, en
                      // vez de intentar detectar si "veníamos de" /mi-avatar o
                      // /profesionales/mi-panel: el orden entre onLoadStart,
                      // onUpdateVisitedHistory y onLoadStop no es fiable al 100%
                      // (varía entre iOS y Android), así que cualquier lógica que
                      // dependiera de ese orden se rompía en la práctica. Es una
                      // llamada ligera, así que no tiene coste real hacerla siempre.
                      if (_lastUserId > 0) _fetchUserAvatar(_lastUserId);
                      // Si acaba de moverse por la zona de profesionales, su
                      // estado puede haber cambiado dentro del WebView (enviar
                      // la ficha, reenviarla tras un rechazo, pasarse a
                      // particular). La barra nativa no se entera sola: se
                      // vuelve a preguntar al servidor. Solo en esas URLs, para
                      // no lanzar una peticion en cada pagina que visite.
                      // 1.2.10: tambien en cualquier pagina mientras la cuenta figura como
                      // profesional, o al volver con ?no_soy_profesional=1. El boton
                      // "Volver a particular" lleva a la portada (no a /profesionales/),
                      // asi que sin esto la barra nativa no se enteraba del cambio.
                      if (_lastUserId > 0 && (nuevaUrl.contains('/profesionales/') || nuevaUrl.contains('no_soy_profesional') || _esProfesional)) {
                        _fetchEsProfesional(_lastUserId);
                      }
                      setState(() { _currentUrl = nuevaUrl; _isLoading = false; _isOffline = false; _selectedTab = _tabFromUrl(nuevaUrl, esProfesional: _esProfesional, fichaProfesionalUrl: _fichaProfesionalUrl); });
                    }
                    await _saveCookies();
                    await _hideAppBanners(controller);
                    await Future.delayed(const Duration(milliseconds: 400));
                    await _checkAndSendToken();
                    _monitorUserChanges();
                  },
                  // El sistema mató el proceso del WebView (poca memoria): recargar
                  // en vez de dejar la pantalla en blanco.
                  onRenderProcessGone: (controller, detail) {
                    if (mounted) _recargarWebViewMuerto();
                  },
                  onWebContentProcessDidTerminate: (controller) {
                    if (mounted) _recargarWebViewMuerto();
                  },
                  onReceivedError: (controller, request, error) {
                    // Mostrar pantalla offline en cualquier error de red.
                    // Ignoramos solo los errores explícitamente de sub-recursos (isForMainFrame == false).
                    // Si isForMainFrame es null (desconocido), también mostramos la pantalla.
                    if (request.isForMainFrame == false) return;
                    if (mounted) {
                      setState(() { _isOffline = true; _isLoading = false; });
                      _pullToRefreshController?.endRefreshing();
                    }
                  },
                  onUpdateVisitedHistory: (controller, url, isReload) {
                    if (url != null) {
                      setState(() { _currentUrl = url.toString(); _selectedTab = _tabFromUrl(url.toString(), esProfesional: _esProfesional, fichaProfesionalUrl: _fichaProfesionalUrl); });
                    }
                  },
                ),

                // ── PANTALLA SIN INTERNET ──────────────────────────────────
                if (_isOffline)
                  Positioned.fill(
                    child: Container(
                      color: Colors.white,
                      child: SafeArea(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Image.asset('assets/logo.png', width: 90, height: 90),
                            const SizedBox(height: 32),
                            Icon(Icons.wifi_off_rounded,
                              size: 72,
                              color: Colors.grey.shade300,
                            ),
                            const SizedBox(height: 24),
                            const Text(
                              'Sin conexión a internet',
                              style: TextStyle(
                                fontSize: 20,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF15418A),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              'Comprueba tu conexión y vuelve a intentarlo.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                fontSize: 15,
                                color: Colors.grey.shade600,
                              ),
                            ),
                            const SizedBox(height: 36),
                            ElevatedButton.icon(
                              onPressed: () {
                                setState(() { _isOffline = false; _isLoading = true; });
                                _controller?.reload();
                              },
                              icon: const Icon(Icons.refresh_rounded),
                              label: const Text('Reintentar'),
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF3BA1DA),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 32, vertical: 14),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(12)),
                                textStyle: const TextStyle(
                                  fontSize: 16, fontWeight: FontWeight.w600),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),

                // Rueda de carga moderna (solo el círculo, sobre la web)
                if (_isLoading)
                  const Positioned.fill(
                    child: IgnorePointer(
                      child: Center(
                        child: _ModernSpinner(),
                      ),
                    ),
                  ),

                // Botón hamburguesa
                if (!_isLoading)
                  Positioned(
                    top: 8, right: 10,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _scaffoldKey.currentState?.openEndDrawer(),
                      child: Container(
                        width: 42, height: 42,
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(
                            colors: [Color(0xFF3BA1DA), Color(0xFF15418A)],
                            begin: Alignment.topLeft,
                            end: Alignment.bottomRight,
                          ),
                          borderRadius: BorderRadius.circular(10),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF15418A).withOpacity(0.35),
                              blurRadius: 8,
                              offset: const Offset(0, 3),
                            ),
                          ],
                        ),
                        child: const Icon(Icons.menu_rounded, size: 24, color: Colors.white),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  // ==================== BOTTOM NAV ====================

  Widget _buildBottomNav() {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 10, offset: const Offset(0, -2)),
        ],
      ),
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: 60,
          child: Row(
            children: [
              _navItem(index: 0, icon: Icons.home_rounded, label: 'Inicio'),
              _navItem(
                index: 1,
                icon: _esProfesional ? Icons.campaign_outlined : Icons.favorite_rounded,
                label: !_esProfesional
                    ? 'Favoritos'
                    : (_soloIntencionProf ? 'Mi alta' : 'Mi anuncio'),
              ),
              _navItemPublicar(),
              _navItem(index: 3, icon: Icons.chat_bubble_outline_rounded, label: 'Mensajes'),
              _navItem(index: 4, icon: Icons.person_outline_rounded, label: 'Cuenta'),
            ],
          ),
        ),
      ),
    );
  }

  // Badge rojo reutilizable para el contador
  Widget _countBadge(int count) {
    return Positioned(
      top: -6,
      right: -10,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        constraints: const BoxConstraints(minWidth: 18, minHeight: 18),
        decoration: BoxDecoration(
          color: const Color(0xFFFF3B30),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: Colors.white, width: 1.5),
        ),
        child: Text(
          count > 99 ? '99+' : '$count',
          textAlign: TextAlign.center,
          style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold, height: 1.1),
        ),
      ),
    );
  }

  Widget _navItem({required int index, required IconData icon, required String label}) {
    final bool selected = _selectedTab == index;
    // Caso especial: tab Cuenta con avatar si está logueado
    if (index == 4 && _avatarUrl != null && _lastUserId > 0) {
      return Expanded(
        child: GestureDetector(
          onTap: () => _onTabTapped(index),
          behavior: HitTestBehavior.opaque,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  Container(
                    width: 26,
                    height: 26,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: selected ? const Color(0xFF15418A) : Colors.grey.withOpacity(0.4),
                        width: 2,
                      ),
                    ),
                    child: ClipOval(
                      child: Image.network(
                        _avatarUrl!,
                        fit: BoxFit.cover,
                        errorBuilder: (_, __, ___) => Icon(
                          Icons.person_rounded,
                          size: 18,
                          color: selected ? const Color(0xFF15418A) : Colors.grey,
                        ),
                      ),
                    ),
                  ),
                  if (_notifCount > 0) _countBadge(_notifCount),
                ],
              ),
              const SizedBox(height: 3),
              Text(
                label,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  color: selected ? const Color(0xFF15418A) : Colors.grey,
                ),
              ),
            ],
          ),
        ),
      );
    }

    // Tab Mensajes con badge
    final bool isMensajes = index == 3;
    return Expanded(
      child: GestureDetector(
        onTap: () => _onTabTapped(index),
        behavior: HitTestBehavior.opaque,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Stack(
              clipBehavior: Clip.none,
              children: [
                Icon(
                  icon,
                  size: 24,
                  color: selected ? const Color(0xFF15418A) : Colors.grey,
                ),
                if (isMensajes && _unreadCount > 0) _countBadge(_unreadCount),
                if (index == 4 && _notifCount > 0) _countBadge(_notifCount),
              ],
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: 10,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                color: selected ? const Color(0xFF15418A) : Colors.grey,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _navItemPublicar() {
    return Expanded(
      child: GestureDetector(
        onTap: () => _onTabTapped(2),
        behavior: HitTestBehavior.opaque,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Container(
              width: 42,
              height: 42,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF3BA1DA), Color(0xFF15418A)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(12),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF15418A).withOpacity(0.3),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: const Icon(Icons.add_rounded, color: Colors.white, size: 26),
            ),
            const SizedBox(height: 3),
            // 1.2.10: una sola linea y centrada ("Completar alta" se partia en dos
            // y la segunda linea quedaba descentrada). FittedBox la encoge si no cabe.
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                !_esProfesional
                    ? 'Publicar'
                    : (_soloIntencionProf ? 'Completar alta' : 'Mi panel'),
                maxLines: 1,
                softWrap: false,
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: Color(0xFF15418A)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ==================== DRAWER CONTENT ====================

  // Colores por categoría (mismos que los marcadores del mapa)
  Color _categoryColor(String slug) {
    if (slug.contains('vacacional')) return const Color(0xFFFF6B9D); // rosa coral
    if (slug.contains('compartir-piso') || slug.contains('habitacion')) return const Color(0xFFAA00FF); // morado
    if (slug.contains('comprar-vivienda') || slug.contains('vendo-vivienda')) return const Color(0xFFFF6D00); // naranja
    if (slug.contains('vivienda')) return const Color(0xFF00C853); // verde
    if (slug.contains('compartir-garaje') || slug.contains('comparto-garaje')) return const Color(0xFFF50057); // rosa
    if (slug.contains('comprar-plaza') || slug.contains('vendo-garaje')) return const Color(0xFF00BCD4); // cyan
    if (slug.contains('garaje')) return const Color(0xFFFFD600); // amarillo
    return const Color(0xFF3BA1DA);
  }

  Widget _buildDrawerContent(BuildContext context) {
    return SizedBox(
      width: MediaQuery.of(context).size.width * 0.85,
      child: Drawer(
        backgroundColor: const Color(0xFFF8FAFC),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header con gradiente
              Container(
                width: double.infinity,
                padding: const EdgeInsets.fromLTRB(20, 18, 16, 18),
                decoration: const BoxDecoration(
                  gradient: LinearGradient(
                    colors: [Color(0xFF15418A), Color(0xFF3BA1DA)],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                ),
                child: Row(
                  children: [
                    Image.asset('assets/logo.png', height: 32),
                    const Spacer(),
                    GestureDetector(
                      onTap: () => Navigator.of(context).pop(),
                      child: Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.15),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.close, color: Colors.white, size: 20),
                      ),
                    ),
                  ],
                ),
              ),

              // Acciones rápidas: Publicar (siempre) + Iniciar sesión (si no logueado)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
                child: Column(
                  children: [
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        onPressed: () {
                          _navigatedFromDrawer = true;
                          Navigator.of(context).pop();
                          if (_esProfesional) {
                            setState(() => _selectedTab = 2);
                            _navigateTo('https://zoomubik.com/profesionales/mi-panel/');
                            return;
                          }
                          Future.delayed(const Duration(milliseconds: 300), () {
                            _controller?.evaluateJavascript(source: "if(typeof abrirModalProvincias==='function'){abrirModalProvincias();}else{window.location.href='https://zoomubik.com/?abrir_publicar=1';}");
                          });
                        },
                        icon: Icon(_esProfesional ? Icons.dashboard_customize_outlined : Icons.add_rounded, size: 20),
                        label: Text(_esProfesional ? 'Mi panel' : 'Publicar anuncio'),
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF15418A),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 13),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                          elevation: 0,
                        ),
                      ),
                    ),
                    if (_lastUserId == 0) ...[
                      const SizedBox(height: 10),
                      SizedBox(
                        width: double.infinity,
                        child: OutlinedButton.icon(
                          onPressed: () {
                            _navigatedFromDrawer = true;
                            Navigator.of(context).pop();
                            Future.delayed(const Duration(milliseconds: 300), _triggerLoginModal);
                          },
                          icon: const Icon(Icons.login_rounded, size: 20),
                          label: const Text('Iniciar sesión'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: const Color(0xFF15418A),
                            side: const BorderSide(color: Color(0xFF15418A), width: 1.5),
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                            textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),

              // Selector de provincia
              Container(
                margin: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withOpacity(0.04),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    const Icon(Icons.location_on_rounded, size: 20, color: Color(0xFF3BA1DA)),
                    const SizedBox(width: 8),
                    Expanded(
                      child: DropdownButtonHideUnderline(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: _provinciaSeleccionada,
                          icon: const Icon(Icons.keyboard_arrow_down_rounded, color: Color(0xFF15418A)),
                          style: const TextStyle(color: Color(0xFF15418A), fontSize: 15, fontWeight: FontWeight.w600),
                          items: kProvincias.entries
                              .map((e) => DropdownMenuItem(value: e.key, child: Text(e.value)))
                              .toList(),
                          onChanged: (val) {
                            if (val != null) {
                              setState(() => _provinciaSeleccionada = val);
                              _saveProvincia(val);
                            }
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),

              // Lista de categorías unificada
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
                  children: [
                    _seccionTitulo('Categorías', Icons.apps_rounded, const Color(0xFF3BA1DA)),
                    const SizedBox(height: 8),
                    ...kCategorias.map((cat) => _categoriaUnificadaCard(cat)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _seccionTitulo(String titulo, IconData icon, Color color) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 0, 4),
      child: Row(
        children: [
          Container(
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: color.withOpacity(0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(icon, size: 16, color: color),
          ),
          const SizedBox(width: 10),
          Text(
            titulo,
            style: const TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.bold,
              color: Color(0xFF15418A),
              letterSpacing: 0.3,
            ),
          ),
        ],
      ),
    );
  }

  Widget _categoriaUnificadaCard(CategoriaUnificada cat) {
    // Color basado en el slug del buscador (que siempre existe)
    final color = _categoryColor(cat.buscadorSlug ?? cat.propietarioSlug ?? '');
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: () => _showSelectorTipo(cat),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: Colors.grey.withOpacity(0.12)),
            ),
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: color.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Center(child: Text(cat.emoji, style: const TextStyle(fontSize: 20))),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    cat.label,
                    style: const TextStyle(
                      fontSize: 14,
                      color: Color(0xFF15418A),
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Icon(Icons.arrow_forward_ios_rounded, size: 14, color: color),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showSelectorTipo(CategoriaUnificada cat) {
    final color = _categoryColor(cat.buscadorSlug ?? cat.propietarioSlug ?? '');

    // Si solo hay una opción, navegar directamente sin modal
    if (cat.buscadorSlug != null && cat.propietarioSlug == null) {
      _navegarACategoria(cat.buscadorSlug!);
      return;
    }
    if (cat.propietarioSlug != null && cat.buscadorSlug == null) {
      _navegarACategoria(cat.propietarioSlug!);
      return;
    }

    // Modal con las dos opciones
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.white,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Handle
              Center(
                child: Container(
                  width: 40, height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey[300],
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // Título con emoji
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(cat.emoji, style: const TextStyle(fontSize: 24)),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      cat.label,
                      style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF15418A),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '¿Qué quieres ver?',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 13, color: Colors.grey[600]),
              ),
              const SizedBox(height: 24),

              // Opción 1: Buscadores
              _opcionSelectorTipo(
                icon: Icons.search_rounded,
                title: 'Personas que buscan',
                subtitle: 'Quieren encontrar ${cat.label.toLowerCase()}',
                color: const Color(0xFF3BA1DA),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _navegarACategoria(cat.buscadorSlug!);
                },
              ),
              const SizedBox(height: 14),

              // Opción 2: Propietarios
              _opcionSelectorTipo(
                icon: Icons.home_work_rounded,
                title: 'Propietarios que ofrecen',
                subtitle: 'Ya tienen ${cat.label.toLowerCase()} disponible',
                color: const Color(0xFFFF6D00),
                onTap: () {
                  Navigator.pop(sheetContext);
                  _navegarACategoria(cat.propietarioSlug!);
                },
              ),

              // Separador
              const SizedBox(height: 28),
              Row(
                children: [
                  Expanded(child: Divider(color: Colors.grey[300], thickness: 1)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      '¿Y si quieres publicar?',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey[600],
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  Expanded(child: Divider(color: Colors.grey[300], thickness: 1)),
                ],
              ),
              const SizedBox(height: 18),

              // Botón Publicar
              _opcionSelectorTipo(
                icon: Icons.add_rounded,
                title: 'Publicar mi anuncio',
                subtitle: cat.label,
                color: const Color(0xFF15418A),
                onTap: () {
                  if (cat.propietarioSlug == null) return;
                  Navigator.pop(sheetContext);
                  if (_lastUserId == 0) {
                    _navigatedFromDrawer = true;
                    Navigator.of(context).pop();
                    Future.delayed(const Duration(milliseconds: 350), _triggerLoginModal);
                    return;
                  }
                  _navegarAPublicarProvincia();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _opcionSelectorTipo({
    required IconData icon,
    required String title,
    required String subtitle,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Material(
      color: color.withOpacity(0.08),
      borderRadius: BorderRadius.circular(14),
      child: InkWell(
        borderRadius: BorderRadius.circular(14),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withOpacity(0.2)),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(icon, color: Colors.white, size: 22),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.bold,
                        color: Color(0xFF15418A),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(fontSize: 12, color: Colors.grey[700]),
                    ),
                  ],
                ),
              ),
              Icon(Icons.arrow_forward_ios_rounded, size: 14, color: color),
            ],
          ),
        ),
      ),
    );
  }
}

// ── Spinner moderno: arco con degradado y cola que se desvanece ──────────────
class _ModernSpinner extends StatefulWidget {
  final double size;
  final double strokeWidth;
  const _ModernSpinner({this.size = 46, this.strokeWidth = 4});

  @override
  State<_ModernSpinner> createState() => _ModernSpinnerState();
}

class _ModernSpinnerState extends State<_ModernSpinner>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1100),
    )..repeat();
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: RotationTransition(
        turns: _c,
        child: CustomPaint(
          painter: _SpinnerPainter(strokeWidth: widget.strokeWidth),
        ),
      ),
    );
  }
}

class _SpinnerPainter extends CustomPainter {
  final double strokeWidth;
  _SpinnerPainter({required this.strokeWidth});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final center = rect.center;
    final radius = (size.shortestSide - strokeWidth) / 2;

    const gradient = SweepGradient(
      colors: [
        Color(0xFF3BA1DA), // azul claro
        Color(0xFF15418A), // azul oscuro
        Color(0xFF3BA1DA), // azul claro
      ],
      stops: [0.0, 0.5, 1.0],
    );

    final paint = Paint()
      ..shader = gradient.createShader(rect)
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    // Arco de ~300° (deja un hueco que crea el efecto de giro)
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      0.0,
      5.2359877, // ~300 grados en radianes
      false,
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant _SpinnerPainter oldDelegate) => false;
}
