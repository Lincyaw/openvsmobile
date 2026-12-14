import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../services/web_panel.dart';

Future<void> showWebPreview(
  BuildContext context,
  List<Uri> links,
  WebPanel? Function() create,
) async {
  final nav = Navigator.of(context);
  final target = await showModalBottomSheet<Uri>(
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
            const Text(
              'Open a web service running on this terminal’s backend.',
            ),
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
  WebPanel? _panel;
  WebViewController? _web;
  bool _failed = false;
  int _progress = 0;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    _panel?.close();
    final panel = _panel = widget.create();
    setState(() {
      _failed = false;
      _progress = 0;
      _web = null;
    });
    try {
      final uri = await panel!.open(widget.target);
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
            if (mounted && panel == _panel && error.isForMainFrame == true) {
              setState(() => _failed = true);
            }
          },
        ),
      );
      if (!mounted || panel != _panel) return;
      setState(() => _web = web);
      await web.loadRequest(uri);
    } catch (_) {
      if (mounted && panel == _panel) setState(() => _failed = true);
    }
  }

  @override
  void dispose() {
    _panel?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final web = _web;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '${widget.target.scheme}://localhost:${widget.target.port}',
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Reload page',
            onPressed: _failed ? _open : web?.reload,
          ),
        ],
      ),
      body: SafeArea(
        child: _failed
            ? Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Could not open this web server.'),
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
