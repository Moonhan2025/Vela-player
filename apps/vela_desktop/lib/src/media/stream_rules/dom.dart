import 'package:html/dom.dart' as html_dom;
import 'package:xml/xml.dart';

import 'diagnostics.dart';

enum DomKind { document, element, text, cdata, attribute }

final class DomNode {
  DomNode._(
    this.kind, {
    this.name = '',
    this.value = '',
    Map<String, String>? attributes,
    this.parent,
  }) : attributes = attributes ?? const <String, String>{},
       _attributeNodes = <String, DomNode>{};

  factory DomNode.document() => DomNode._(DomKind.document);

  factory DomNode.element(String name, Map<String, String> attributes) {
    final node = DomNode._(
      DomKind.element,
      name: name.toLowerCase(),
      attributes: Map.unmodifiable(attributes),
    );
    for (final entry in node.attributes.entries) {
      final attribute = DomNode._(
        DomKind.attribute,
        name: entry.key,
        value: entry.value,
        parent: node,
      );
      node._attributeNodes[entry.key] = attribute;
    }
    return node;
  }

  factory DomNode.text(String value) => DomNode._(DomKind.text, value: value);

  factory DomNode.cdata(String value) => DomNode._(DomKind.cdata, value: value);

  final DomKind kind;
  final String name;
  final String value;
  final Map<String, String> attributes;
  DomNode? parent;
  final List<DomNode> children = <DomNode>[];
  final Map<String, DomNode> _attributeNodes;

  bool get isDocument => kind == DomKind.document;
  bool get isElement => kind == DomKind.element;
  bool get isText => kind == DomKind.text || kind == DomKind.cdata;
  bool get isAttribute => kind == DomKind.attribute;

  void addChild(DomNode child) {
    child.parent = this;
    children.add(child);
  }

  DomNode get root {
    var current = this;
    while (current.parent != null) {
      current = current.parent!;
    }
    return current;
  }

  String? attribute(String attributeName) {
    final lower = attributeName.toLowerCase();
    final direct = attributes[lower];
    if (direct != null) return direct;
    for (final entry in attributes.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  DomNode? attributeNode(String attributeName) {
    final lower = attributeName.toLowerCase();
    for (final entry in _attributeNodes.entries) {
      if (entry.key.toLowerCase() == lower) return entry.value;
    }
    return null;
  }

  List<DomNode> get attributeNodes => List.unmodifiable(_attributeNodes.values);

  String get rawValue => readValue();

  String readValue([SelectorBudget? budget]) {
    if (isAttribute || isText) {
      budget?.consume(value.length);
      return value;
    }
    if (isDocument || isElement) return _collectInnerText(budget);
    return '';
  }

  String _collectInnerText(SelectorBudget? budget) {
    final buffer = StringBuffer();
    void visit(DomNode node) {
      budget?.consume();
      if (node.isText) {
        budget?.consume(node.value.length);
        buffer.write(node.value);
        return;
      }
      for (final child in node.children) {
        visit(child);
      }
    }

    visit(this);
    return buffer.toString();
  }
}

List<DomNode> domDescendants(DomNode node, {required bool includeSelf}) {
  final result = <DomNode>[];
  void collect(DomNode current, bool include) {
    if (include) result.add(current);
    for (final child in current.children) {
      collect(child, true);
    }
  }

  collect(node, includeSelf);
  return result;
}

List<DomNode> domDescendantElements(DomNode node, {required bool includeSelf}) {
  if (node.isDocument) {
    final result = <DomNode>[];
    void collect(DomNode current) {
      if (current.isElement) result.add(current);
      for (final child in current.children) {
        collect(child);
      }
    }

    for (final child in node.children) {
      collect(child);
    }
    return result;
  }
  if (!node.isElement) return const <DomNode>[];
  final result = <DomNode>[];
  void collect(DomNode current, bool include) {
    if (include && current.isElement) result.add(current);
    for (final child in current.children) {
      if (child.isElement) collect(child, true);
    }
  }

  collect(node, includeSelf);
  return result;
}

bool matchesXPathTest(DomNode node, String test) {
  if (test == 'node()') return true;
  if (test == 'text()') return node.isText;
  if (test == '*') return node.isElement;
  if (!node.isElement) return false;
  if (!test.contains(':')) return node.name == test.toLowerCase();
  final local = test.split(':').last.toLowerCase();
  return node.name == local || node.name.endsWith(':$local');
}

List<DomNode> _domNodesFromXml(XmlDocument document) {
  final root = DomNode.document();
  final stack = <(XmlNode, DomNode)>[];
  for (final child in document.children.reversed) {
    stack.add((child, root));
  }
  while (stack.isNotEmpty) {
    final (xmlNode, parent) = stack.removeLast();
    if (xmlNode is XmlElement) {
      final attributes = <String, String>{};
      for (final attribute in xmlNode.attributes) {
        attributes[attribute.name.qualified.toLowerCase()] = attribute.value;
      }
      final element = DomNode.element(xmlNode.name.qualified, attributes);
      parent.addChild(element);
      for (final child in xmlNode.children.reversed) {
        stack.add((child, element));
      }
    } else if (xmlNode is XmlCDATA) {
      parent.addChild(DomNode.cdata(xmlNode.value));
    } else if (xmlNode is XmlText) {
      parent.addChild(DomNode.text(xmlNode.value));
    }
  }
  return <DomNode>[root];
}

DomNode domNodeFromXml(XmlDocument document) =>
    _domNodesFromXml(document).first;

DomNode domNodeFromHtml(html_dom.Document document) {
  final root = DomNode.document();
  final stack = <(html_dom.Node, DomNode)>[];
  for (final child in document.nodes.reversed) {
    stack.add((child, root));
  }
  while (stack.isNotEmpty) {
    final (htmlNode, parent) = stack.removeLast();
    if (htmlNode is html_dom.Element) {
      final tag = (htmlNode.localName ?? '').toLowerCase();
      final attributes = <String, String>{};
      for (final entry in htmlNode.attributes.entries) {
        attributes[entry.key.toString().toLowerCase()] = entry.value;
      }
      final element = DomNode.element(tag, attributes);
      parent.addChild(element);
      for (final child in htmlNode.nodes.reversed) {
        stack.add((child, element));
      }
    } else if (htmlNode is html_dom.Text) {
      parent.addChild(DomNode.text(htmlNode.data));
    } else if (htmlNode is html_dom.Comment) {
      // Comments are ignored by the layer used for rule extraction.
    }
  }
  return root;
}

void validateDomTree(
  DomNode root, {
  required int maxDepth,
  required int maxNodes,
}) {
  final stack = <(DomNode, int)>[];
  for (final child in root.children.reversed) {
    stack.add((child, 1));
  }
  var nodes = 0;
  while (stack.isNotEmpty) {
    final (node, depth) = stack.removeLast();
    if (node.isElement && depth > maxDepth) {
      throw const StreamRuleFormatException('xml_depth_exceeded');
    }
    nodes += 1;
    if (nodes > maxNodes) {
      throw const StreamRuleFormatException('xml_node_limit');
    }
    if (node.isElement) {
      for (final child in node.children.reversed) {
        stack.add((child, depth + 1));
      }
    }
  }
}
