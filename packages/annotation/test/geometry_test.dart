import 'dart:convert';
import 'dart:io';

import 'package:scribbleshot_annotation/annotation.dart';
import 'package:test/test.dart';

void main() {
  final fixture = jsonDecode(
    File('../protocol/fixtures/geometry.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final example in fixture['cases'] as List) {
    test('geometry contract: ${example['name']}', () {
      final stroke = Stroke.fromJson(example['stroke'] as Map<String, dynamic>);
      final actual = outline(stroke), expected = example['polygons'] as List;
      expect(actual, hasLength(expected.length));
      for (var i = 0; i < actual.length; i++) {
        expect(actual[i], hasLength((expected[i] as List).length));
        for (var j = 0; j < actual[i].length; j++) {
          expect(actual[i][j].x, closeTo(expected[i][j][0] as num, 1e-6));
          expect(actual[i][j].y, closeTo(expected[i][j][1] as num, 1e-6));
        }
      }
    });
  }

  test('eraser follows tapered stroke edges rather than its bounding box', () {
    final stroke = Stroke(
      id: 'taper',
      tool: Brush.pen,
      color: '#AA66CC80',
      width: 10,
      points: [Sample(2, 3, 1), Sample(12, 3, 0)],
    );
    expect(hitsStroke(stroke, 2, 7), isTrue);
    expect(hitsStroke(stroke, 12, 7), isFalse);
    expect(hitsStroke(stroke, 12, 3.5), isTrue);
    expect(strokeOpacity(stroke), closeTo(128 / 255, 1e-9));
    final highlighter = Stroke(
      id: 'highlight',
      tool: Brush.highlighter,
      color: '#AA66CC80',
      width: 10,
      points: [Sample(2, 3, 0), Sample(12, 3, 1)],
    );
    expect(hitsStroke(highlighter, 12, 7), isTrue);
    expect(strokeOpacity(highlighter), closeTo(128 / 255 * 0.35, 1e-9));
  });

  test(
    'shared messages preserve stroke and document fields in both directions',
    () {
      final messages = jsonDecode(
        File('../protocol/fixtures/messages.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      var strokes = 0, documents = 0;
      for (final message in [
        ...messages['clientToServer'] as List,
        ...messages['serverToClient'] as List,
      ]) {
        if (message['stroke'] != null) {
          expect(
            Stroke.fromJson(message['stroke'] as Map<String, dynamic>).toJson(),
            message['stroke'],
          );
          strokes++;
        }
        for (final stroke in (message['add'] as List?) ?? []) {
          expect(
            Stroke.fromJson(stroke as Map<String, dynamic>).toJson(),
            stroke,
          );
          strokes++;
        }
        final snapshots = [
          ...?message['documents'] as List?,
          if (message['document'] != null) message['document'],
        ];
        for (final doc in snapshots) {
          expect(Document.fromJson(doc as Map<String, dynamic>).toJson(), doc);
          documents++;
        }
      }
      expect(strokes, 2);
      expect(documents, 4); // Includes the MCP-origin doc_added fixture.
    },
  );
}
