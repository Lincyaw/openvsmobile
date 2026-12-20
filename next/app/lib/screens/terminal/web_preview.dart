import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import '../../services/web_panel.dart';

Future<void> showWebPreview(
  BuildContext context,
  List<Uri> links,
  WebPanel? Function() create, {
  Uri? destination,
}) async {
  final nav = Navigator.of(context);
  final target =
      destination ??
      await showModalBottomSheet<Uri>(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        showDragHandle: true,
        builder: (_) => _PortPicker(links: links),
      );
  if (!context.mounted || target == null) return;
  await nav.push(
    MaterialPageRoute<void>(
      builder: (_) => _Browser(target: target, create: create),
    ),
  );
}

class _PortPicker extends StatefulWidget {
  const _PortPicker({required this.links});
  final List<Uri> links;

  @override
  State<_PortPicker> createState() => _PortPickerState();
}

class _PortPickerState extends State<_PortPicker> {
  bool _https = false;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          20,
          0,
          20,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Preview web server',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 8),
            const Text('Open a web service running on this backend.'),
            if (widget.links.isNotEmpty) ...[
              const SizedBox(height: 20),
              Text(
                'Links from this terminal',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              for (final link in widget.links)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('${link.scheme}://localhost:${link.port}'),
                  subtitle:
                      link.hasQuery || link.hasFragment || link.path.length > 1
                      ? const Text('Open full link with launch parameters')
                      : null,
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(context, link),
                ),
            ],
            const SizedBox(height: 16),
            if (widget.links.isNotEmpty)
              const Text('Or open a port without launch parameters'),
            const SizedBox(height: 8),
            Form(
              child: Builder(
                builder: (context) {
                  void submit() {
                    final form = Form.of(context);
                    if (form.validate()) form.save();
                  }

                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: TextFormField(
                          decoration: const InputDecoration(
                            labelText: 'Port',
                            hintText: '5173',
                            border: OutlineInputBorder(),
                          ),
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                            LengthLimitingTextInputFormatter(5),
                          ],
                          validator: (value) {
                            final port = int.tryParse(value ?? '') ?? 0;
                            return port < 1 || port > 65535
                                ? 'Enter 1–65535'
                                : null;
                          },
                          onSaved: (value) => Navigator.pop(
                            context,
                            Uri(
                              scheme: _https ? 'https' : 'http',
                              host: 'localhost',
                              port: int.parse(value!),
                            ),
                          ),
                          onFieldSubmitted: (_) => submit(),
                        ),
                      ),
                      const SizedBox(width: 12),
                      FilledButton(
                        onPressed: submit,
                        child: const Text('Open'),
                      ),
                    ],
                  );
                },
              ),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Use HTTPS for this port'),
              subtitle: const Text(
                'Local development certificates are accepted.',
              ),
              value: _https,
              onChanged: (v) => setState(() => _https = v),
            ),
          ],
        ),
      ),
    );
  }
}

class _Browser extends StatefulWidget {
  const _Browser({required this.target, required this.create});
  final Uri target;
  final WebPanel? Function() create;

  @override
  State<_Browser> createState() => _BrowserState();
}

class _BrowserState extends State<_Browser> {
  static const _lifecycle = MethodChannel('dev.lincyaw.mobilecode/web_preview');
  MethodChannel? _rendererEvents;
  WebPanel? _panel;
  WebViewController? _web;
  String? _error;
  int _progress = 0;

  @override
  void initState() {
    super.initState();
    _open();
  }

  void _close() {
    _rendererEvents?.setMethodCallHandler(null);
    _rendererEvents = null;
    _web = null;
    _panel?.close();
    _panel = null;
  }

  void _fail(
    WebPanel? panel, [
    String message = 'Could not open this web server.',
  ]) {
    if (!mounted || panel != _panel) return;
    _close();
    setState(() => _error = message);
  }

  Future<void> _open() async {
    _close();
    final panel = _panel = widget.create();
    if (panel == null) {
      _fail(null);
      return;
    }
    setState(() {
      _error = null;
      _progress = 0;
    });
    try {
      final uri = await panel.open(widget.target);
      if (!mounted || panel != _panel) return;
      final web = WebViewController();
      await web.setJavaScriptMode(JavaScriptMode.unrestricted);
      await web.setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            final next = Uri.tryParse(request.url);
            return next?.scheme == 'http' &&
                    next?.host == uri.host &&
                    next?.port == uri.port
                ? NavigationDecision.navigate
                : NavigationDecision.prevent;
          },
          onProgress: (value) {
            if (mounted && panel == _panel) setState(() => _progress = value);
          },
          onWebResourceError: (error) {
            if (error.isForMainFrame == true) _fail(panel);
          },
        ),
      );
      if (!mounted || panel != _panel) return;
      final platform = web.platform;
      if (platform is AndroidWebViewController) {
        // Scope callbacks to this view. A late exit from an old renderer
        // must never close the replacement created by Try again.
        final id = platform.webViewIdentifier;
        _rendererEvents = MethodChannel('${_lifecycle.name}/$id')
          ..setMethodCallHandler((call) async {
            if (call.method == 'rendererGone') {
              _fail(panel, 'The web viewer stopped.');
            }
          });
        await _lifecycle.invokeMethod<void>('watch', {
          'id': id,
          'origin': uri.origin,
        });
        if (!mounted || panel != _panel) return;
      }
      setState(() => _web = web);
      await web.loadRequest(uri);
    } catch (_) {
      _fail(panel);
    }
  }

  @override
  void dispose() {
    _close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final web = _web;
    final error = _error;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '${widget.target.scheme}://localhost:${widget.target.port}',
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Reload page',
            onPressed: error != null ? _open : web?.reload,
          ),
        ],
      ),
      body: SafeArea(
        child: error != null
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(error),
                    const SizedBox(height: 12),
                    FilledButton(
                      onPressed: _open,
                      child: const Text('Try again'),
                    ),
                  ],
                ),
              )
            : Stack(
                children: [
                  if (web != null)
                    WebViewWidget(controller: web)
                  else
                    const Center(child: Text('Connecting to web server…')),
                  if (_progress < 100)
                    LinearProgressIndicator(
                      value: _progress == 0 ? null : _progress / 100,
                    ),
                ],
              ),
      ),
    );
  }
}
