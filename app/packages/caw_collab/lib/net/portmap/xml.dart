// A small bounded XML reader for UPnP descriptions and SOAP replies, which are untrusted: caps on bytes, depth,
// elements, attributes and text, and a time limit; no DTDs, so no entity expansion. Names are compared without
// their namespace prefix.
import 'dart:convert';

/// The reader's limits.
class XmlLimits {
  const XmlLimits({
    this.maxBytes = 64 * 1024,
    this.maxDepth = 16,
    this.maxElements = 2048,
    this.maxAttributes = 32,
    this.maxTextChars = 4096,
    this.maxTime = const Duration(milliseconds: 500),
  });

  final int maxBytes;
  final int maxDepth;
  final int maxElements;
  final int maxAttributes;

  /// The most characters of text one element keeps.
  final int maxTextChars;
  final Duration maxTime;
}

/// Thrown by [parseXml] for input that is malformed or past a limit.
class XmlError implements Exception {
  XmlError(this.message);
  final String message;
  @override
  String toString() => 'XmlError: $message';
}

/// One element: its local [name] (prefix dropped), attributes by local name, children and its own text.
class XmlElement {
  XmlElement(this.name);

  final String name;
  final Map<String, String> attributes = {};
  final List<XmlElement> children = [];
  final StringBuffer _text = StringBuffer();

  /// The element's own text (not its children's), trimmed.
  String get text => _text.toString().trim();

  /// The first child named [name], or null.
  XmlElement? child(String name) {
    for (final c in children) {
      if (c.name == name) return c;
    }
    return null;
  }

  /// The trimmed text of the first child named [name], or null.
  String? childText(String name) => child(name)?.text;

  /// This element and every element below it named [name], depth first.
  Iterable<XmlElement> descendants(String name) sync* {
    for (final c in children) {
      if (c.name == name) yield c;
      yield* c.descendants(name);
    }
  }
}

/// Parses [bytes] as UTF-8 XML into its root element. Throws only [XmlError].
XmlElement parseXml(List<int> bytes, {XmlLimits limits = const XmlLimits()}) {
  if (bytes.length > limits.maxBytes) throw XmlError('document over ${limits.maxBytes} bytes');
  final String s;
  try {
    s = utf8.decode(bytes);
  } on FormatException {
    throw XmlError('not UTF-8');
  }
  return _XmlParser(s, limits).parse();
}

class _XmlParser {
  _XmlParser(this.s, this.limits);

  final String s;
  final XmlLimits limits;
  final _clock = Stopwatch()..start();
  var i = 0;
  var elements = 0;
  var steps = 0;

  void _tick() {
    if (++steps & 0xff == 0 && _clock.elapsed > limits.maxTime) throw XmlError('took over ${limits.maxTime}');
  }

  XmlElement parse() {
    if (s.startsWith('﻿')) i = 1;
    XmlElement? root;
    final stack = <XmlElement>[];
    while (i < s.length) {
      _tick();
      if (s.startsWith('<?', i)) {
        i = _after('?>', i + 2);
      } else if (s.startsWith('<!--', i)) {
        i = _after('-->', i + 4);
      } else if (s.startsWith('<![CDATA[', i)) {
        if (stack.isEmpty) throw XmlError('CDATA outside the root');
        final end = _indexOf(']]>', i + 9);
        _addText(stack.last, s.substring(i + 9, end));
        i = end + 3;
      } else if (s.startsWith('<!', i)) {
        throw XmlError('DTDs and declarations are not allowed');
      } else if (s.startsWith('</', i)) {
        final end = _indexOf('>', i + 2);
        final name = _local(s.substring(i + 2, end).trim());
        if (stack.isEmpty || stack.last.name != name) throw XmlError('unexpected </$name>');
        stack.removeLast();
        i = end + 1;
      } else if (s.codeUnitAt(i) == 0x3c /* < */) {
        if (root != null && stack.isEmpty) throw XmlError('more than one root');
        final el = _openTag(stack.length);
        if (stack.isEmpty) {
          root = el.$1;
        } else {
          stack.last.children.add(el.$1);
        }
        if (!el.$2) stack.add(el.$1);
      } else {
        var end = s.indexOf('<', i);
        if (end < 0) end = s.length;
        final raw = s.substring(i, end);
        if (stack.isEmpty) {
          if (raw.trim().isNotEmpty) throw XmlError('text outside the root');
        } else {
          _addText(stack.last, _decode(raw));
        }
        i = end;
      }
    }
    if (root == null) throw XmlError('no root element');
    if (stack.isNotEmpty) throw XmlError('<${stack.last.name}> not closed');
    return root;
  }

  /// Reads `<name attr="v" ...>` or `.../>` at [i]; returns the element and whether it closed itself.
  (XmlElement, bool) _openTag(int depth) {
    if (depth >= limits.maxDepth) throw XmlError('deeper than ${limits.maxDepth}');
    if (++elements > limits.maxElements) throw XmlError('more than ${limits.maxElements} elements');
    i++;
    final nameStart = i;
    while (i < s.length && !_isSpace(s.codeUnitAt(i)) && s[i] != '>' && s[i] != '/') {
      i++;
    }
    if (i == nameStart) throw XmlError('empty tag name');
    final el = XmlElement(_local(s.substring(nameStart, i)));
    while (true) {
      _tick();
      while (i < s.length && _isSpace(s.codeUnitAt(i))) {
        i++;
      }
      if (i >= s.length) throw XmlError('unterminated tag <${el.name}>');
      if (s.startsWith('/>', i)) {
        i += 2;
        return (el, true);
      }
      if (s[i] == '>') {
        i++;
        return (el, false);
      }
      final eq = s.indexOf('=', i);
      if (eq < 0) throw XmlError('attribute without a value in <${el.name}>');
      final attr = s.substring(i, eq).trim();
      if (attr.isEmpty || attr.contains(RegExp(r'[\s<>/]'))) throw XmlError('bad attribute in <${el.name}>');
      i = eq + 1;
      while (i < s.length && _isSpace(s.codeUnitAt(i))) {
        i++;
      }
      if (i >= s.length || (s[i] != '"' && s[i] != "'")) throw XmlError('unquoted attribute in <${el.name}>');
      final quote = s[i];
      final end = _indexOf(quote, i + 1);
      final value = s.substring(i + 1, end);
      if (value.length > limits.maxTextChars) throw XmlError('attribute over ${limits.maxTextChars} characters');
      if (el.attributes.length >= limits.maxAttributes) throw XmlError('too many attributes');
      el.attributes[_local(attr)] = _decode(value);
      i = end + 1;
    }
  }

  void _addText(XmlElement el, String t) {
    if (el._text.length + t.length > limits.maxTextChars) throw XmlError('text over ${limits.maxTextChars} characters');
    el._text.write(t);
  }

  int _indexOf(String what, int from) {
    final at = s.indexOf(what, from);
    if (at < 0) throw XmlError('unterminated construct, expected "$what"');
    return at;
  }

  int _after(String what, int from) => _indexOf(what, from) + what.length;

  static String _local(String name) {
    final colon = name.indexOf(':');
    return colon < 0 ? name : name.substring(colon + 1);
  }

  static bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d;

  static final _entity = RegExp(r'&(#x[0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,4});');

  static String _decode(String raw) {
    if (!raw.contains('&')) return raw;
    // An '&' that does not start a well-formed reference is malformed.
    if (raw.replaceAll(_entity, '').contains('&')) throw XmlError('bad "&"');
    return raw.replaceAllMapped(_entity, (m) {
      final e = m[1]!;
      switch (e) {
        case 'lt':
          return '<';
        case 'gt':
          return '>';
        case 'amp':
          return '&';
        case 'quot':
          return '"';
        case 'apos':
          return "'";
      }
      int? code;
      if (e.startsWith('#x')) {
        code = int.tryParse(e.substring(2), radix: 16);
      } else if (e.startsWith('#')) {
        code = int.tryParse(e.substring(1));
      }
      if (code == null || code == 0 || code > 0x10ffff || (code >= 0xd800 && code <= 0xdfff)) {
        throw XmlError('unknown entity &$e;');
      }
      return String.fromCharCode(code);
    });
  }
}
