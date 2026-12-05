import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const AladProApp());

const navy = Color(0xFF101827);
const panel = Color(0xFF1B2638);
const teal = Color(0xFF36D6C3);
const _audioMethods = MethodChannel('alad.pro/system_audio');
const _audioEvents = EventChannel('alad.pro/system_audio_events');

class AladProApp extends StatelessWidget {
  const AladProApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    title: 'ALAD PRO',
    theme: ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      scaffoldBackgroundColor: navy,
      colorScheme: ColorScheme.fromSeed(seedColor: teal, brightness: Brightness.dark),
    ),
    home: const HomePage(),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});
  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final TextEditingController _keyController = TextEditingController();
  final TextEditingController _inputController = TextEditingController();
  String _mode = 'العربية الفصحى';
  String _model = 'Gemini (ترجمة سحابية)';
  String _noise = 'إيقاف';
  double _sensitivity = 0.65;
  bool _listening = false, _busy = false, _showKey = false;
  String _recognized = '', _translated = '', _status = 'جاهز';
  String _lastError = '';
  StreamSubscription<dynamic>? _audioSubscription;
  bool _requestInProgress = false;
  Timer? _sessionTimer;
  int _elapsedSeconds = 0;
  int _translatedChunks = 0;
  bool _overlayVisible = false;

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  Future<void> _loadSettings() async {
    final p = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _keyController.text = p.getString('gemini_key') ?? '';
      _mode = p.getString('arabic_mode') ?? 'العربية الفصحى';
      _model = p.getString('model') ?? 'Gemini (ترجمة سحابية)';
      _noise = p.getString('noise') ?? 'إيقاف';
      _sensitivity = p.getDouble('sensitivity') ?? 0.65;
    });
  }

  Future<void> _saveSettings() async {
    final p = await SharedPreferences.getInstance();
    await p.setString('gemini_key', _keyController.text.trim());
    await p.setString('arabic_mode', _mode);
    await p.setString('model', _model);
    await p.setString('noise', _noise);
    await p.setDouble('sensitivity', _sensitivity);
  }

  Future<void> _startSystemAudio() async {
    if (_keyController.text.trim().isEmpty) {
      _message('أضف مفتاح Gemini API من الإعدادات أولاً.');
      return;
    }
    try {
      setState(() { _lastError = ''; _recognized = ''; _translated = ''; _status = 'بانتظار موافقة أندرويد'; });
      final started = await _audioMethods.invokeMethod<bool>('startCapture') ?? false;
      if (!started) {
        setState(() => _status = 'تعذر بدء التقاط صوت النظام');
        return;
      }
      await _audioSubscription?.cancel();
      _audioSubscription = _audioEvents.receiveBroadcastStream().listen(
        (event) {
          if (event is Uint8List) _processAudioChunk(event);
          else if (event is List<int>) _processAudioChunk(Uint8List.fromList(event));
        },
        onError: (e) {
          if (mounted) setState(() { _lastError = 'خطأ بالتقاط صوت النظام: $e'; _listening = false; _status = 'توقف الالتقاط'; });
        },
      );
      if (mounted) {
        setState(() { _listening = true; _status = 'يلتقط صوت النظام'; _elapsedSeconds = 0; _translatedChunks = 0; });
        _sessionTimer?.cancel();
        _sessionTimer = Timer.periodic(const Duration(seconds: 1), (_) {
          if (mounted && _listening) {
            setState(() => _elapsedSeconds++);
            _updateOverlay();
          }
        });
        _tryShowOverlayIfAllowed();
      }
    } on PlatformException catch (e) {
      if (mounted) setState(() { _lastError = e.message ?? e.code; _status = 'تعذر الالتقاط'; });
    } catch (e) {
      if (mounted) setState(() { _lastError = '$e'; _status = 'تعذر الالتقاط'; });
    }
  }

  Future<void> _stopSystemAudio() async {
    try {
      await _audioMethods.invokeMethod<void>('stopCapture');
    } catch (_) {}
    await _audioSubscription?.cancel();
    _audioSubscription = null;
    _sessionTimer?.cancel();
    if (mounted) setState(() { _listening = false; _status = 'متوقف'; });
    try { await _audioMethods.invokeMethod<void>('updateOverlay', {'text': _translated.isEmpty ? 'تم إيقاف الالتقاط' : _translated, 'stats': 'المدة ${_formatDuration(_elapsedSeconds)} • $_translatedChunks مقطع'}); } catch (_) {}
  }

  Uint8List _wav(Uint8List pcm) {
    const sampleRate = 16000, channels = 1, bits = 16;
    final byteRate = sampleRate * channels * bits ~/ 8;
    final header = ByteData(44);
    void putText(int offset, String value) {
      for (var i = 0; i < value.length; i++) {
        header.setUint8(offset + i, value.codeUnitAt(i));
      }
    }
    putText(0, 'RIFF');
    header.setUint32(4, pcm.length + 36, Endian.little);
    putText(8, 'WAVE');
    putText(12, 'fmt ');
    header.setUint32(16, 16, Endian.little);
    header.setUint16(20, 1, Endian.little);
    header.setUint16(22, channels, Endian.little);
    header.setUint32(24, sampleRate, Endian.little);
    header.setUint32(28, byteRate, Endian.little);
    header.setUint16(32, channels * bits ~/ 8, Endian.little);
    header.setUint16(34, bits, Endian.little);
    putText(36, 'data');
    header.setUint32(40, pcm.length, Endian.little);
    return Uint8List.fromList([...header.buffer.asUint8List(), ...pcm]);
  }

  Future<void> _processAudioChunk(Uint8List pcm) async {
    if (_requestInProgress || pcm.isEmpty || !mounted) return;
    _requestInProgress = true;
    setState(() => _busy = true);
    try {
      final key = _keyController.text.trim();
      final audio = base64Encode(_wav(pcm));
      final style = _mode == 'اللهجة العراقية'
          ? 'Translate into natural everyday Iraqi Arabic dialect.'
          : 'Translate into accurate Modern Standard Arabic (الفصحى).';
      final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=${Uri.encodeQueryComponent(key)}');
      final response = await http.post(uri,
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'contents': [{
            'parts': [
              {'text': 'Listen to this audio segment. Transcribe the audible English speech and translate it into Arabic. $style Return only the Arabic translation. If no intelligible speech is present, return an empty response.'},
              {'inline_data': {'mime_type': 'audio/wav', 'data': audio}}
            ]
          }],
          'generationConfig': {'temperature': 0.2}
        })).timeout(const Duration(seconds: 35));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('خدمة Gemini أعادت الخطأ ${response.statusCode}. تحقق من المفتاح والإنترنت.');
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final candidates = data['candidates'] as List?;
      final parts = candidates?.first['content']?['parts'] as List?;
      final result = parts?.map((e) => e['text'] ?? '').join().trim() ?? '';
      if (result.isNotEmpty && mounted) {
        setState(() {
          _recognized = 'صوت النظام — مقطع صوتي جديد';
          _translated = _translated.isEmpty ? result : '$_translated\n$result';
          _translatedChunks++;
        });
        _updateOverlay();
      }
    } on TimeoutException {
      if (mounted) setState(() => _lastError = 'تأخر اتصال الترجمة. سيستمر التقاط الصوت.');
    } catch (e) {
      if (mounted) setState(() => _lastError = e.toString().replaceFirst('Exception: ', ''));
    } finally {
      _requestInProgress = false;
      if (mounted) setState(() => _busy = false);
    }
  }

  String _formatDuration(int seconds) {
    final h = seconds ~/ 3600;
    final m = (seconds % 3600) ~/ 60;
    final sec = seconds % 60;
    return h > 0 ? '${h.toString().padLeft(2, '0')}:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}' : '${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}';
  }

  int get _wordCount => _translated.trim().isEmpty ? 0 : _translated.trim().split(RegExp(r'\s+')).length;
  String get _sessionStats => 'المدة ${_formatDuration(_elapsedSeconds)} • $_translatedChunks مقطع • $_wordCount كلمة';

  Future<void> _tryShowOverlayIfAllowed() async {
    try {
      final allowed = await _audioMethods.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (allowed) {
        await _audioMethods.invokeMethod<void>('showOverlay', {'text': _translated.isEmpty ? 'بانتظار الترجمة…' : _translated, 'stats': _sessionStats});
        if (mounted) setState(() => _overlayVisible = true);
      }
    } catch (_) {}
  }

  Future<void> _toggleOverlay() async {
    try {
      final allowed = await _audioMethods.invokeMethod<bool>('hasOverlayPermission') ?? false;
      if (!allowed) {
        await _audioMethods.invokeMethod<void>('requestOverlayPermission');
        _message('فعّل السماح بالظهور فوق التطبيقات، ثم ارجع واضغط الزر مرة ثانية.');
        return;
      }
      if (_overlayVisible) {
        await _audioMethods.invokeMethod<void>('hideOverlay');
        if (mounted) setState(() => _overlayVisible = false);
      } else {
        await _audioMethods.invokeMethod<void>('showOverlay', {'text': _translated.isEmpty ? 'بانتظار الترجمة…' : _translated, 'stats': _sessionStats});
        if (mounted) setState(() => _overlayVisible = true);
      }
    } on PlatformException catch (e) { _message(e.message ?? 'تعذر تشغيل النافذة العائمة'); }
  }

  Future<void> _updateOverlay() async {
    if (!_overlayVisible) return;
    try { await _audioMethods.invokeMethod<void>('updateOverlay', {'text': _translated, 'stats': _sessionStats}); } catch (_) {}
  }

  Future<void> _translateManual(String text) async {
    if (_keyController.text.trim().isEmpty) {
      _message('أضف مفتاح Gemini API من الإعدادات أولاً.');
      return;
    }
    setState(() => _busy = true);
    try {
      final style = _mode == 'اللهجة العراقية' ? 'Iraqi Arabic dialect' : 'Modern Standard Arabic';
      final uri = Uri.parse('https://generativelanguage.googleapis.com/v1beta/models/gemini-2.0-flash:generateContent?key=${Uri.encodeQueryComponent(_keyController.text.trim())}');
      final response = await http.post(uri, headers: {'Content-Type': 'application/json'}, body: jsonEncode({
        'contents': [{'parts': [{'text': 'Translate this English text into $style. Return only the translation:\n$text'}]}],
        'generationConfig': {'temperature': 0.2}
      })).timeout(const Duration(seconds: 25));
      if (response.statusCode < 200 || response.statusCode >= 300) throw Exception('خطأ ترجمة ${response.statusCode}');
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final parts = (data['candidates'] as List).first['content']['parts'] as List;
      final result = parts.map((e) => e['text'] ?? '').join().trim();
      if (mounted) setState(() => _translated = result);
    } catch (e) {
      if (mounted) setState(() => _lastError = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _message(String s) => ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s), behavior: SnackBarBehavior.floating));

  @override
  void dispose() {
    _audioSubscription?.cancel();
    _sessionTimer?.cancel();
    _audioMethods.invokeMethod<void>('hideOverlay');
    _audioMethods.invokeMethod<void>('stopCapture');
    _keyController.dispose();
    _inputController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.rtl,
    child: Scaffold(
      appBar: AppBar(
        backgroundColor: navy,
        title: const Row(children: [
          Icon(Icons.graphic_eq_rounded, color: teal, size: 27),
          SizedBox(width: 9),
          Text('ALAD PRO', style: TextStyle(fontWeight: FontWeight.w800, letterSpacing: 1)),
        ]),
        actions: [IconButton(onPressed: _openSettings, icon: const Icon(Icons.tune_rounded), tooltip: 'الإعدادات')],
      ),
      body: SafeArea(child: ListView(
        padding: const EdgeInsets.fromLTRB(18, 10, 18, 24),
        children: [
          _header(),
          const SizedBox(height: 18),
          _languagePanel(),
          const SizedBox(height: 14),
          _listenPanel(),
          const SizedBox(height: 14),
          _statsPanel(),
          const SizedBox(height: 14),
          _translationPanel(),
          const SizedBox(height: 14),
          _manualPanel(),
          if (_lastError.isNotEmpty) ...[
            const SizedBox(height: 12),
            _errorPanel(_lastError),
          ],
          const SizedBox(height: 14),
          const Center(child: Text('يلتقط صوت تشغيل التطبيقات بموافقة أندرويد • الترجمة تحتاج إنترنت ومفتاح Gemini', style: TextStyle(color: Colors.white38, fontSize: 11), textAlign: TextAlign.center)),
        ],
      )),
    ),
  );

  Widget _header() => Container(
    padding: const EdgeInsets.all(18),
    decoration: BoxDecoration(
      gradient: const LinearGradient(colors: [Color(0xFF183A4A), Color(0xFF202B43)], begin: Alignment.topRight, end: Alignment.bottomLeft),
      borderRadius: BorderRadius.circular(22),
      border: Border.all(color: teal.withOpacity(.22)),
    ),
    child: Row(children: [
      Container(width: 48, height: 48, decoration: BoxDecoration(color: teal.withOpacity(.13), borderRadius: BorderRadius.circular(15)), child: const Icon(Icons.graphic_eq_rounded, color: teal, size: 27)),
      const SizedBox(width: 13),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('ترجمة صوت النظام مباشرة', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        Text(_status, style: const TextStyle(color: teal, fontSize: 12)),
      ])),
      Container(width: 9, height: 9, decoration: BoxDecoration(color: _listening ? Colors.greenAccent : Colors.white24, shape: BoxShape.circle)),
    ]),
  );

  Widget _languagePanel() => _panel(
    title: 'اللغات والترجمة',
    icon: Icons.language_rounded,
    child: Column(children: [
      Row(children: [
        Expanded(child: _languageTile('من', 'صوت التطبيقات', Icons.speaker_rounded)),
        const Padding(padding: EdgeInsets.symmetric(horizontal: 9), child: Icon(Icons.arrow_back_rounded, color: teal)),
        Expanded(child: _languageTile('إلى', _mode, Icons.translate_rounded)),
      ]),
      const SizedBox(height: 13),
      Row(children: [
        const Text('صيغة العربية', style: TextStyle(color: Colors.white70)),
        const Spacer(),
        _choiceChip('الفصحى', _mode == 'العربية الفصحى', () => setState(() => _mode = 'العربية الفصحى')),
        const SizedBox(width: 7),
        _choiceChip('العراقية', _mode == 'اللهجة العراقية', () => setState(() => _mode = 'اللهجة العراقية')),
      ]),
    ]),
  );

  Widget _languageTile(String label, String value, IconData icon) => Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(color: navy.withOpacity(.65), borderRadius: BorderRadius.circular(14)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(label, style: const TextStyle(color: Colors.white38, fontSize: 11)),
      const SizedBox(height: 6),
      Row(children: [Icon(icon, size: 16, color: teal), const SizedBox(width: 6), Expanded(child: Text(value, style: const TextStyle(fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis))]),
    ]),
  );

  Widget _listenPanel() => _panel(
    title: 'التقاط صوت الجهاز',
    icon: Icons.speaker_group_rounded,
    child: Column(children: [
      Text(_listening ? 'يتم التقاط صوت التطبيقات المسموح بها' : 'شغّل الفيديو أو الصوت ثم ابدأ الالتقاط', style: const TextStyle(color: Colors.white70), textAlign: TextAlign.center),
      const SizedBox(height: 16),
      GestureDetector(
        onTap: _listening ? _stopSystemAudio : _startSystemAudio,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 250),
          width: 82, height: 82,
          decoration: BoxDecoration(shape: BoxShape.circle, color: _listening ? Colors.redAccent.withOpacity(.18) : teal.withOpacity(.15), border: Border.all(color: _listening ? Colors.redAccent : teal, width: 2), boxShadow: [BoxShadow(color: (_listening ? Colors.redAccent : teal).withOpacity(.12), blurRadius: 22, spreadRadius: 4)]),
          child: Icon(_listening ? Icons.stop_rounded : Icons.speaker_rounded, color: _listening ? Colors.redAccent : teal, size: 36),
        ),
      ),
      const SizedBox(height: 10),
      Text(_listening ? 'إيقاف التقاط صوت النظام' : 'بدء التقاط صوت النظام', style: const TextStyle(fontWeight: FontWeight.bold)),
      const SizedBox(height: 13),
      SizedBox(width: double.infinity, child: OutlinedButton.icon(onPressed: _toggleOverlay, icon: Icon(_overlayVisible ? Icons.picture_in_picture_alt : Icons.open_in_new_rounded), label: Text(_overlayVisible ? 'إخفاء النافذة العائمة' : 'إظهار الترجمة فوق التطبيقات'))),
      const SizedBox(height: 9),
      const Text('التقاط صوت التطبيقات لا يستخدم مسار الميكروفون. بعض التطبيقات تمنع التقاط صوتها. النافذة العائمة تحتاج إذن الظهور فوق التطبيقات.', style: TextStyle(color: Colors.white38, fontSize: 10), textAlign: TextAlign.center),
    ]),
  );

  Widget _statsPanel() => _panel(
    title: 'عدادات الجلسة',
    icon: Icons.timer_outlined,
    child: Row(children: [
      Expanded(child: _statTile('مدة الالتقاط', _formatDuration(_elapsedSeconds), Icons.timer)),
      const SizedBox(width: 8),
      Expanded(child: _statTile('المقاطع المترجمة', '$_translatedChunks', Icons.subtitles)),
      const SizedBox(width: 8),
      Expanded(child: _statTile('عدد الكلمات', '$_wordCount', Icons.text_fields)),
    ]),
  );

  Widget _statTile(String label, String value, IconData icon) => Container(
    padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 7),
    decoration: BoxDecoration(color: navy.withOpacity(.7), borderRadius: BorderRadius.circular(13)),
    child: Column(children: [Icon(icon, color: teal, size: 18), const SizedBox(height: 7), Text(value, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17)), const SizedBox(height: 3), Text(label, style: const TextStyle(color: Colors.white54, fontSize: 10), textAlign: TextAlign.center)]),
  );

  Widget _translationPanel() => _panel(
    title: 'الترجمة',
    icon: Icons.subtitles_rounded,
    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const Text('المصدر', style: TextStyle(color: Colors.white54, fontSize: 12)),
      const SizedBox(height: 6),
      Text(_recognized.isEmpty ? 'بانتظار صوت التطبيقات...' : _recognized, style: const TextStyle(fontSize: 14, height: 1.5)),
      const Divider(height: 24, color: Colors.white12),
      Row(children: [const Text('الترجمة العربية', style: TextStyle(color: teal, fontSize: 12, fontWeight: FontWeight.bold)), const Spacer(), if (_busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))]),
      const SizedBox(height: 7),
      SelectableText(_translated.isEmpty ? 'ستظهر الترجمة هنا...' : _translated, style: const TextStyle(fontSize: 17, height: 1.7)),
      if (_translated.isNotEmpty) Align(alignment: Alignment.centerLeft, child: IconButton(onPressed: () async { await Clipboard.setData(ClipboardData(text: _translated)); _message('تم نسخ الترجمة'); }, icon: const Icon(Icons.copy_rounded, size: 19))),
    ]),
  );

  Widget _manualPanel() => _panel(
    title: 'ترجمة نص يدوي',
    icon: Icons.edit_note_rounded,
    child: Column(children: [
      TextField(controller: _inputController, minLines: 2, maxLines: 4, textDirection: TextDirection.ltr, decoration: InputDecoration(hintText: 'اكتب نصاً باللغة الإنجليزية...', filled: true, fillColor: navy, border: OutlineInputBorder(borderRadius: BorderRadius.circular(13), borderSide: BorderSide.none))),
      const SizedBox(height: 10),
      SizedBox(width: double.infinity, child: FilledButton.icon(onPressed: _busy ? null : () { if (_inputController.text.trim().isNotEmpty) _translateManual(_inputController.text.trim()); }, icon: const Icon(Icons.translate), label: const Text('ترجمة النص'))),
    ]),
  );

  Widget _errorPanel(String error) => Container(padding: const EdgeInsets.all(12), decoration: BoxDecoration(color: Colors.red.withOpacity(.10), borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.redAccent.withOpacity(.3))), child: Row(children: [const Icon(Icons.info_outline, color: Colors.redAccent), const SizedBox(width: 9), Expanded(child: Text(error, style: const TextStyle(color: Colors.white70, fontSize: 12)))]));

  Widget _panel({required String title, required IconData icon, required Widget child}) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(color: panel, borderRadius: BorderRadius.circular(19), border: Border.all(color: Colors.white.withOpacity(.045))),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [Icon(icon, color: teal, size: 19), const SizedBox(width: 8), Text(title, style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15))]),
      const SizedBox(height: 15), child,
    ]),
  );

  Widget _choiceChip(String text, bool selected, VoidCallback tap) => InkWell(
    onTap: () { tap(); _saveSettings(); },
    borderRadius: BorderRadius.circular(30),
    child: Container(padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 8), decoration: BoxDecoration(color: selected ? teal.withOpacity(.16) : navy, borderRadius: BorderRadius.circular(30), border: Border.all(color: selected ? teal : Colors.white12)), child: Text(text, style: TextStyle(color: selected ? teal : Colors.white70, fontSize: 12, fontWeight: FontWeight.w600))),
  );

  void _openSettings() {
    showModalBottomSheet(context: context, isScrollControlled: true, backgroundColor: panel, builder: (ctx) => Directionality(
      textDirection: TextDirection.rtl,
      child: StatefulBuilder(builder: (ctx, refresh) => Padding(
        padding: EdgeInsets.fromLTRB(20, 18, 20, MediaQuery.of(ctx).viewInsets.bottom + 24),
        child: SingleChildScrollView(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
          const Text('الإعدادات المتقدمة', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
          const SizedBox(height: 18),
          const Text('محرك معالجة الصوت'),
          const SizedBox(height: 7),
          DropdownButtonFormField<String>(value: _model, items: const [
            DropdownMenuItem(value: 'Gemini (ترجمة سحابية)', child: Text('Gemini — صوت وترجمة سحابية')),
            DropdownMenuItem(value: 'Whisper (غير مدمج بعد)', child: Text('Whisper — غير مدمج بعد')),
            DropdownMenuItem(value: 'Parakeet (غير مدمج بعد)', child: Text('Parakeet — غير مدمج بعد')),
            DropdownMenuItem(value: 'Zipformer (غير مدمج بعد)', child: Text('Zipformer — غير مدمج بعد')),
          ], onChanged: (v) { if (v != null) { setState(() => _model = v); refresh(() {}); } }),
          const SizedBox(height: 12),
          const Text('مفتاح Gemini API'),
          const SizedBox(height: 7),
          TextField(controller: _keyController, obscureText: !_showKey, decoration: InputDecoration(hintText: 'ألصق مفتاح API هنا', suffixIcon: IconButton(onPressed: () { setState(() => _showKey = !_showKey); refresh(() {}); }, icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility)))),
          const SizedBox(height: 10),
          const Text('التقاط النظام لا يحتاج إذن الميكروفون؛ تظهر نافذة موافقة أندرويد عند بدء الالتقاط. بعض التطبيقات تمنع التقاط الصوت.', style: TextStyle(color: Colors.orangeAccent, fontSize: 11, height: 1.5)),
          const SizedBox(height: 18),
          FilledButton(onPressed: () async { await _saveSettings(); if (ctx.mounted) Navigator.pop(ctx); _message('تم حفظ الإعدادات'); }, child: const Text('حفظ الإعدادات')),
        ])),
      )),
    ));
  }
}
